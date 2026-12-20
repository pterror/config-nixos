{ ... }:
''
  screencopy {
    # Pre-checks the share picker's "allow a restore token" box, so apps that
    # ask to keep their selection (OBS's PipeWire capture) get it back on the
    # next launch instead of prompting again.
    allow_token_by_default = true
  }
''
