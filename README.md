# CM3588-fan-control

A script that replaces the factory pwm-fan controller driver with custom temperature curves.

# CM3588 NAS Kit (SDK carrier) – Quiet Fan Control (OMV/Debian)

This guide documents the exact steps I used to take manual control of the 5V fan header on a **CM3588 NAS Kit (SDK carrier)** running **OpenMediaVault (Debian)**, replacing the kernel’s `pwm_fan` auto-control with a quiet userspace controller.


## 0) Background

Out of the box, the fan header is controlled by the kernel module:

- Module: `pwm_fan` (shows up as `pwm_fan` in `lsmod`)
- hwmon device: `pwmfan` exposing `pwm1` / `pwm1_enable`
- thermal cooling device: `pwm-fan` with states 0..5

Manual writes to `/sys/class/hwmon/.../pwm1` get overwritten because the kernel driver keeps enforcing its own state.

Goal:
- Disable the kernel’s `pwm_fan` module
- Drive the PWM directly via `/sys/class/pwm/...`
- Use a quiet, reliable minimum speed (no whine)
- Add hysteresis so it doesn’t oscillate around thresholds
- Start on boot via systemd

---

## 1) Verify current fan control (diagnostic)

### 1.1 Find the pwmfan hwmon device
```bash
for d in /sys/class/hwmon/hwmon*; do
  echo "== $d ($(cat $d/name 2>/dev/null)) =="
  ls $d | egrep -i 'pwm|fan|temp' || true
  echo
done
```

You should see something like:
- `hwmonXX (pwmfan)` with `pwm1` and `pwm1_enable`

### 1.2 Confirm the kernel module is loaded
```bash
lsmod | grep pwm_fan || true
```

---

## 2) Identify the correct PWM controller (no guessing)

The `pwm-fan` Device Tree node contains a `pwms` property pointing at the real PWM controller, channel, and period.

### 2.1 Dump the `pwms` property (read-only)
```bash
hexdump -Cv /sys/firmware/devicetree/base/pwm-fan/pwms
```

In my case, it decoded to:
- phandle `0x1cc`
- channel `0`
- period `0xC350` = `50000 ns` (20 kHz)
- flags `0`

### 2.2 Map the phandle to a DT node
```bash
sudo bash -lc '
PH=000001cc
for p in /sys/firmware/devicetree/base/**/phandle; do
  [ -f "$p" ] || continue
  v=$(hexdump -Cv "$p" 2>/dev/null | awk "NR==1{print $2$3$4$5}")
  if [ "$v" = "$PH" ]; then
    echo "MATCH: $p"
    echo "NODE : $(dirname "$p")"
    echo
  fi
done'
```

For me this returned:
- `NODE : /sys/firmware/devicetree/base/pwm@fd8b0010`

### 2.3 Map that to `/sys/class/pwm/pwmchipN`
```bash
ls -l /sys/class/pwm/
readlink -f /sys/class/pwm/pwmchip0
readlink -f /sys/class/pwm/pwmchip1
readlink -f /sys/class/pwm/pwmchip2
readlink -f /sys/class/pwm/pwmchip3
```

Because `fd8b0010` was seen, the match was:
- `pwm@fd8b0010` → `/sys/class/pwm/pwmchip0`

So the fan output is:
- **PWM chip:** `pwmchip0`
- **Channel:** `pwm0`

---

## 3) Disable kernel auto-control (blacklist `pwm_fan`)

Do this so the kernel stops fighting direct writes.

### 3.1 Blacklist
```bash
echo 'blacklist pwm_fan' | sudo tee /etc/modprobe.d/blacklist-pwm-fan.conf
```

### 3.2 Reboot
```bash
sudo reboot
```

### 3.3 Confirm it’s gone after reboot
```bash
lsmod | grep pwm_fan || echo "OK: pwm_fan not loaded"
```

> Note: On OMV, `update-initramfs` may not exist; in my setup blacklisting alone worked.

---

## 4) Manual PWM sanity tests (and discovering inverted PWM)

### 4.1 Export pwm0 (if missing)
```bash
sudo sh -c 'test -d /sys/class/pwm/pwmchip0/pwm0 || echo 0 > /sys/class/pwm/pwmchip0/export'
PWM=/sys/class/pwm/pwmchip0/pwm0
ls -la $PWM
```

### 4.2 Configure a baseline frequency
I experimented and found higher frequencies reduced whine. I ended up going with **80 kHz**:

- 80 kHz → period = `12500 ns`

**Important discovery:** The output is **inverted** on this board:
- `duty_cycle = 0` → **FULL ON**
- `duty_cycle = period` → **OFF**

Proof test:
```bash
PWM=/sys/class/pwm/pwmchip0/pwm0

echo 0 | sudo tee $PWM/enable
echo 12500 | sudo tee $PWM/period
echo 1 | sudo tee $PWM/enable

echo 0     | sudo tee $PWM/duty_cycle   # FULL ON
sleep 2
echo 12500 | sudo tee $PWM/duty_cycle   # OFF
sleep 2
```

### 4.3 Find a quiet minimum that reliably starts
I tested and found:
- `period=12500`
- `duty_cycle=8000`

My fans start reliably from off and stay quiet (no whine).

---

## 5) Install the final fan control script (with hysteresis)

### 5.1 Save the script
Copy the file from this doc (also provided as a separate `nas-fanctl.sh` file).

Location:
- `/usr/local/sbin/nas-fanctl.sh`

Make executable:
```bash
sudo chmod +x /usr/local/sbin/nas-fanctl.sh
```

### 5.2 Run it manually (foreground test)
```bash
sudo /usr/local/sbin/nas-fanctl.sh
```

Stop it with:
```bash
Ctrl+C
```

---

## 6) Create a systemd service so it starts on boot

### 6.1 Create unit file
```bash
sudo tee /etc/systemd/system/nas-fanctl.service >/dev/null <<'EOF'
[Unit]
Description=NAS fan control (SoC + NVMe temps)
After=multi-user.target

[Service]
Type=simple
ExecStart=/usr/local/sbin/nas-fanctl.sh
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
```

### 6.2 Enable and start
```bash
sudo systemctl daemon-reload
sudo systemctl enable --now nas-fanctl.service
```

### 6.3 Check status
```bash
systemctl status nas-fanctl.service --no-pager
```

---

## 7) How the final logic works

Sensors:
- SoC temp: `/sys/class/thermal/thermal_zone0/temp`
- NVMe temps: `/sys/class/hwmon/hwmon*/temp1_input` where `name` == `nvme`

Use:
- `max_temp = max(soc_temp, hottest_nvme_temp)`

PWM behavior:
- PWM frequency: **80 kHz** (`period=12500`)
- **Inverted output**
- OFF below 45°C
- Quiet minimum at 45–54°C (`duty_cycle=8000`)
- Full ON at ≥55°C (`duty_cycle=0`)
- Hysteresis avoids rapid toggling:
  - OFF→MIN at 45°C, MIN→OFF at 42°C
  - MIN→MAX at 55°C, MAX→MIN at 52°C

You can tune these thresholds in the script.

---

## 8) Troubleshooting

### Fan doesn’t respond / writes fail with “Device or resource busy”
- `pwm_fan` is still loaded and owns the PWM.
- Check:
  ```bash
  lsmod | grep pwm_fan
  ```
- Ensure blacklist exists:
  ```bash
  cat /etc/modprobe.d/blacklist-pwm-fan.conf
  ```
- Reboot.

### Fan behaves backwards (OFF when you expect ON)
- The output is inverted. Confirm with:
  - `duty_cycle=0` should be full on
  - `duty_cycle=PERIOD` should be off

### Want different minimum speed
- Change `MIN_ON_DC` (e.g., 7000..9000) and test.

### Want different thresholds
- Adjust hysteresis thresholds: `ON_AT`, `OFF_AT`, `MAX_AT`, `BACK_FROM_MAX_AT`.

---

## 9) Files included

- `nas-fanctl.md` (this document)
- `nas-fanctl.sh` (final script)

