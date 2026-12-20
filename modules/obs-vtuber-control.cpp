/* OBS plugin for the VTuber setup (modules/vtuber.nix): lets the setup's
 * controller make OBS exit without asking for confirmation.
 *
 * Inert unless VTUBER_OBS_CONTROL names a socket path. Then it listens on
 * that Unix socket, one connection at a time, for two requests.
 *
 * "loaded\n": answered "loaded TITLE\n" once OBS has finished loading
 * (OBS_FRONTEND_EVENT_FINISHED_LOADING, after it has shown its main
 * window), TITLE being the main window's title then; the setup's startup
 * wait tells from it whether it will recognize that window.
 *
 * "exit\n": answered "exiting\n"; from then on, until OBS exits, the
 * plugin works toward it: once OBS
 * has finished loading, it asks every output that would make OBS ask for
 * confirmation to stop, and closes the main window -- OBS's own exit path
 * -- once none would and no modal dialog is open. A modal dialog is the
 * user's unfinished interaction (Settings, say); it stays theirs to answer.
 *
 * It closes the main window once. OBS asks to confirm exiting while an
 * output is active (OBSBasic::shouldPromptForClose), checked in the same
 * UI-thread call as the plugin's own check. It can also refuse or ask for
 * reasons the frontend API doesn't show:
 * - not ready (OBSBasic::isReadyToClose: multitrack video setup, an Auth
 *   sub-loop, a YouTube check): OBS retries the close itself a second
 *   later, and that retry's check runs outside the plugin, which meanwhile
 *   keeps stopping outputs;
 * - an automatic remux running (OBSRemux): closing asks whether to abort
 *   it, and a No is the user's answer, so the plugin doesn't ask again. */

#include <obs-frontend-api.h>
#include <obs-module.h>

#include <QApplication>
#include <QMetaObject>
#include <QObject>
#include <QTimer>
#include <QWidget>

#include <atomic>
#include <cerrno>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>

#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

OBS_DECLARE_MODULE()

namespace {

/* One of the frontend's outputs, as BasicOutputHandler::Active() counts
 * it. */
struct Output {
	obs_output_t *(*get)();
	/* The frontend's own flag for it, set and cleared by its start and
	 * stop signals together with the one Active() reads. */
	bool (*flag)();
	void (*stop)();
	/* Whether its stop was asked for since it last stopped: asked again,
	 * the frontend forces it to stop, which can cut a recording short. */
	bool asked;
};

/* The main window's title when loading finished, for "loaded"; set once,
 * before `finished` is. */
std::string loadedTitle;
std::atomic<bool> finished;

/* UI thread only. */
bool loaded;
bool requested;
bool exiting;
Output outputs[] = {
	{obs_frontend_get_streaming_output, obs_frontend_streaming_active, obs_frontend_streaming_stop, false},
	{obs_frontend_get_recording_output, obs_frontend_recording_active, obs_frontend_recording_stop, false},
	{obs_frontend_get_replay_buffer_output, obs_frontend_replay_buffer_active, obs_frontend_replay_buffer_stop,
	 false},
	{obs_frontend_get_virtualcam_output, obs_frontend_virtualcam_active, obs_frontend_stop_virtualcam, false},
};
QTimer *ticker;
bool closeTried;

/* Requests from the listener thread go to the UI thread through this
 * object; deleting it at unload drops the ones not yet delivered. */
std::mutex contextLock;
QObject *context;

int listenFd = -1;
std::thread listener;
std::string socketPath;
std::atomic<bool> unloading;
std::mutex clientLock;
int clientFd = -1;

/* Whether `output` keeps OBS from exiting without asking, and asks it to
 * stop if so: read from libobs's state of the output each time, plus the
 * frontend's flag, which outlasts that state by the time its stop signal
 * takes to arrive. */
bool settle(Output &output)
{
	obs_output_t *out = output.get();
	/* Running, or reconnecting. */
	bool running = obs_output_active(out);
	/* A stream delay that has not run out: counted by the frontend
	 * (delayActive) before the output itself runs. */
	bool delayed = out && obs_output_get_active_delay(out) > 0;
	bool blocks = running || delayed || output.flag();
	if ((running || delayed) && !output.asked) {
		output.asked = true;
		if (delayed)
			/* OBS's own forced stop, as its exit stops outputs: a
			 * delayed stream's normal stop is queued behind its
			 * delayed data (obs_output_delay_stop), so it takes the
			 * delay. */
			obs_output_force_stop(out);
		else
			output.stop();
	}
	if (!blocks)
		output.asked = false;
	obs_output_release(out);
	return blocks;
}

void step()
{
	if (exiting)
		return;
	bool blocked = false;
	for (Output &output : outputs)
		blocked = settle(output) || blocked;
	if (blocked || closeTried || QApplication::activeModalWidget())
		return;
	closeTried = true;
	auto *main = static_cast<QWidget *>(obs_frontend_get_main_window());
	blog(LOG_INFO, "[vtuber-control] exiting as requested");
	/* OBS exits within the call unless it refuses (see the top); the
	 * exit event ends the steps. */
	if (!main->close())
		blog(LOG_INFO, "[vtuber-control] OBS refused to close for now");
}

void begin()
{
	if (!loaded || !requested || exiting || ticker->isActive())
		return;
	ticker->start(100);
	/* Queued, so that what loading queued runs first: OBS queues the
	 * outputs its command line starts (--startvirtualcam), and one starting
	 * after the main window closed would run into OBS's teardown. */
	QMetaObject::invokeMethod(context, step, Qt::QueuedConnection);
}

void onEvent(enum obs_frontend_event event, void *)
{
	switch (event) {
	case OBS_FRONTEND_EVENT_FINISHED_LOADING:
		loadedTitle = static_cast<QWidget *>(obs_frontend_get_main_window())->windowTitle().toStdString();
		finished = true;
		loaded = true;
		begin();
		break;
	case OBS_FRONTEND_EVENT_EXIT:
		/* The frontend API is about to go away. */
		exiting = true;
		ticker->stop();
		break;
	default:
		break;
	}
}

void request()
{
	std::lock_guard<std::mutex> guard(contextLock);
	if (!context)
		return;
	QMetaObject::invokeMethod(
		context,
		[] {
			requested = true;
			begin();
		},
		Qt::QueuedConnection);
}

void serve(int fd)
{
	char buffer[32];
	size_t length = 0;
	while (length < sizeof(buffer) - 1) {
		ssize_t n = read(fd, buffer + length, sizeof(buffer) - 1 - length);
		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			return;
		length += size_t(n);
		if (memchr(buffer, '\n', length))
			break;
	}
	std::string reply;
	std::string asked(buffer, length);
	if (asked == "exit\n") {
		request();
		reply = "exiting\n";
	} else if (asked == "loaded\n") {
		while (!finished) {
			if (unloading)
				return;
			/* Anything but "nothing to read yet" (the asker closed or
			 * reset the connection, or it failed) ends the wait. */
			char byte;
			ssize_t n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
			if (n < 0 && errno == EINTR)
				continue;
			if (!(n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)))
				return;
			usleep(100 * 1000);
		}
		reply = "loaded " + loadedTitle + "\n";
	} else {
		return;
	}
	if (write(fd, reply.data(), reply.size()) < 0)
		blog(LOG_WARNING, "[vtuber-control] reply: %s", strerror(errno));
}

void acceptLoop()
{
	for (;;) {
		int fd = accept4(listenFd, nullptr, nullptr, SOCK_CLOEXEC);
		if (fd < 0) {
			if (errno == EINTR || errno == ECONNABORTED)
				continue;
			/* Unload shut the socket down. */
			return;
		}
		{
			std::lock_guard<std::mutex> guard(clientLock);
			clientFd = fd;
		}
		if (!unloading)
			serve(fd);
		{
			std::lock_guard<std::mutex> guard(clientLock);
			clientFd = -1;
		}
		close(fd);
	}
}

} // namespace

bool obs_module_load(void)
{
	const char *path = getenv("VTUBER_OBS_CONTROL");
	if (!path || !*path)
		return true;
	sockaddr_un address = {};
	address.sun_family = AF_UNIX;
	if (strlen(path) >= sizeof(address.sun_path)) {
		blog(LOG_ERROR, "[vtuber-control] socket path too long: %s", path);
		return true;
	}
	socketPath = path;
	strcpy(address.sun_path, path);

	/* Loading runs on the UI thread, so these belong to it. */
	context = new QObject();
	ticker = new QTimer(context);
	QObject::connect(ticker, &QTimer::timeout, step);
	obs_frontend_add_event_callback(onEvent, nullptr);

	/* The socket's directory (the unit's runtime directory) is the
	 * caller's alone. */
	listenFd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	unlink(path);
	if (listenFd < 0 || bind(listenFd, reinterpret_cast<sockaddr *>(&address), sizeof(address)) < 0 ||
	    listen(listenFd, 4) < 0) {
		blog(LOG_ERROR, "[vtuber-control] listening on %s: %s", path, strerror(errno));
		if (listenFd >= 0)
			close(listenFd);
		listenFd = -1;
		return true;
	}
	listener = std::thread(acceptLoop);
	blog(LOG_INFO, "[vtuber-control] listening on %s", path);
	return true;
}

void obs_module_unload(void)
{
	if (listenFd >= 0) {
		unloading = true;
		{
			std::lock_guard<std::mutex> guard(clientLock);
			if (clientFd >= 0)
				shutdown(clientFd, SHUT_RDWR);
		}
		shutdown(listenFd, SHUT_RDWR);
		listener.join();
		close(listenFd);
		unlink(socketPath.c_str());
	}
	std::lock_guard<std::mutex> guard(contextLock);
	/* Unload runs from ~OBSApp (obs_shutdown), on the UI thread after its
	 * event loop has ended. */
	delete context;
	context = nullptr;
	ticker = nullptr;
}
