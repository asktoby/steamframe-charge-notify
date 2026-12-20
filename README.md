# steamframe-charge-notify
Steam Frame "Fully Charged" notifier - installer / uninstaller

Get a notification on your phone or PC when your Steam Frame is fully charged

Installs a small systemd *user* service that watches the battery and sends a
push notification to https://ntfy.sh/StmFrm_Charged when the device is on
charge and reaches 100%.

Each install generates its own random topic (StmFrmChrg_<random>) so multiple
users never collide. The URL to subscribe to is printed at install time and
saved to subscribe-url.txt (in the install dir and next to this script).

Everything lives in your home directory, so it works on SteamOS's read-only
root filesystem and needs no sudo.

Usage:
  ./steamframe-charge-notify.sh install     Install and start the service
  ./steamframe-charge-notify.sh uninstall   Stop and remove everything
  ./steamframe-charge-notify.sh status      Show service state + battery info

# Example usage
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
Test notification sent to https://ntfy.sh/StmFrmChrg_a5ed8ae3c8d7a096
