local _ = require("gettext")
return {
    fullname = _("Tailscale VPN"),
    description = _("Secure remote access and file sync via Tailscale"),
    author = "Victoria B.",
    version = "1.6.0-rc.1",
    dependencies = {},
    can_configure = true,
    has_widget = true,
}