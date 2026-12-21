# steamframe-charge-notify

Get charging progress notifications on your phone or PC for your Steam Frame.

![screenshot](20261221_184919000_iOS.PNG)

# To Install

- Download steamframe-charge-notify.sh to your Steam Frame and run it (no root required)
- Install the free ntfy app on your phone (https://apps.apple.com/us/app/ntfy/id1625396347 or https://play.google.com/store/apps/details?id=io.heckel.ntfy&hl=en-US&pli=1).
- Run `steamframe-charge-notify.sh install` on your Steam Frame and follow instructions therein.
- Subscribe to the provided topic in the ntfy app when prompted to do so.

# How it works

Installs a small systemd *user* service that watches the battery and sends a
push notification for each 10% charge milestone, up to 100%. Notifications
include an estimated completion time when the battery reports one or enough
charging progress has been observed.

Each install generates its own random topic (StmFrmChrg_<random>) so multiple
users never collide. Reinstalling reuses the existing topic when either the
saved config or `StmFrmChrg_subscribe_url.txt` from the previous install is
present. The URL to subscribe to is printed at install time and saved to
subscribe-url.txt (in the install dir and next to this script).

Everything lives in your home directory, so it works on SteamOS's read-only
root filesystem and needs no sudo.

# Usage:
## Installation
`./steamframe-charge-notify.sh install     Install and start the service`
## Uninstallation
`./steamframe-charge-notify.sh uninstall   Stop and remove everything`
## Status
`./steamframe-charge-notify.sh status      Show service state + battery info`

# Example usage
```
$ ./steamframe-charge-notify.sh install
==> Writing files
==> Enabling and starting service
Created symlink '/home/steamos/.config/systemd/user/default.target.wants/steamframe-charge-notify.service' → '/home/steamos/.config/systemd/user/steamframe-charge-notify.service'.
==> Installed.

  Subscribe to this in the ntfy app:
    URL:   https://ntfy.sh/StmFrmChrg_aed88dj327fj3a6
    Topic: StmFrmChrg_aed88dj327fj3a6

==> Saved to: /home/steamos/.local/share/steamframe-charge-notify/subscribe-url.txt
==>       and: /home/steamos/Documents/frame-charge-notify/StmFrmChrg_subscribe_url.txt
==> Try it:    ./steamframe-charge-notify.sh test   (after subscribing)
==> Settings:  /home/steamos/.config/steamframe-charge-notify/config

#To test it
[steamos@frame frame-charge-notify]$ ./steamframe-charge-notify.sh test
Test notification sent to https://ntfy.sh/StmFrmChrg_aed88dj327fj3a6
```
