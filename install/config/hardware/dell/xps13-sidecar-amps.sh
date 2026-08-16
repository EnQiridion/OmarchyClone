# Enable the temporary sidecar amplifier workaround on the exact Dell XPS 13 model that needs it.

if omarchy-hw-dell-xps13-sidecar-amps; then
  omarchy-pkg-add dell-xps13-sidecar-amps &&
    sudo dell-xps13-sidecar-amps-apply
fi
