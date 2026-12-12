# External drives: mounted when plugged in, unmounted when removed, never
# waited for at boot. A fstab mount is stopped when its device goes away;
# x-systemd.wanted-by on the device unit starts it when the device appears.
# Unit names are from `systemd-escape -p --suffix=device <device path>`.
{ ... }:
{
  fileSystems."/mnt/ssd" = {
    device = "/dev/disk/by-uuid/bebf695a-55e9-404d-ac26-66640b257639";
    fsType = "btrfs";
    options = [
      "nofail"
      "x-systemd.wanted-by=dev-disk-by\\x2duuid-bebf695a\\x2d55e9\\x2d404d\\x2dac26\\x2d66640b257639.device"
    ];
  };
}
