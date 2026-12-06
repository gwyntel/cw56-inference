# Tailscale auth key — REQUIRED before the final ISO build

This box joins the tailnet automatically at first boot, exactly like
clockie-kiosk. It needs its OWN reusable auth key — do NOT reuse clockie's
key (one key per machine, so a key can be revoked without breaking the other).

How to mint one (Gwyneth, in the Tailscale admin console):
1. Admin console → Settings → Keys → Generate auth key.
2. Reusable: yes. Expiry: none (or a long expiry you will renew).
3. Tags: `tag:ssh` (same as the other boxes) — adjust if the tailnet policy
   wants this box tagged differently.
4. Save the key (it starts with `tskey-auth-`) to a file named `authkey`
   in THIS directory, mode 600:
   `install -m 600 /path/to/key tailscale/authkey`
5. Rebuild the ISO. The build only bakes the key in when the file exists
   (the Nix config checks for it); without it the ISO still builds, but
   the box will boot un-joined and need a manual `tailscale up`.

The `authkey` file itself is intentionally NOT committed (see .gitignore).
Never make this repo public while it holds a live key.
