#!/bin/bash
set -euo pipefail

CHIP="/sys/class/pwm/pwmchip0"
PWM="$CHIP/pwm0"

# 80 kHz
PERIOD_NS=12500

# Inverted output on this board:
# duty_cycle = 0        => FULL ON
# duty_cycle = PERIOD   => OFF
OFF_DC=$PERIOD_NS
MIN_ON_DC=8000
MAX_ON_DC=0

# Hysteresis thresholds (°C)
ON_AT=55
OFF_AT=50

MAX_AT=65
BACK_FROM_MAX_AT=60

SOC_ZONE="/sys/class/thermal/thermal_zone0/temp"

read_mdeg() { cat "$1" 2>/dev/null || echo 0; }

nvme_max_temp_mdeg() {
  local max=0
  for d in /sys/class/hwmon/hwmon*; do
    [ -f "$d/name" ] || continue
    if [ "$(cat "$d/name")" = "nvme" ] && [ -f "$d/temp1_input" ]; then
      t=$(cat "$d/temp1_input")
      if (( t > max )); then max=$t; fi
    fi
  done
  echo "$max"
}

ensure_pwm_ready() {
  if [ ! -d "$PWM" ]; then
    echo 0 > "$CHIP/export"
  fi
  echo 0 > "$PWM/enable" 2>/dev/null || true
  echo "$PERIOD_NS" > "$PWM/period"
  echo "$OFF_DC" > "$PWM/duty_cycle"
  echo 1 > "$PWM/enable"
}

ensure_pwm_ready

# mode: 0=OFF, 1=MIN, 2=MAX
mode=0

while true; do
  soc_c=$(( $(read_mdeg "$SOC_ZONE") / 1000 ))
  nvme_c=$(( $(nvme_max_temp_mdeg) / 1000 ))

  max_c=$soc_c
  if (( nvme_c > max_c )); then max_c=$nvme_c; fi

  # Update mode with hysteresis
  case "$mode" in
    0) # OFF
       if (( max_c >= ON_AT )); then mode=1; fi
       ;;
    1) # MIN
       if (( max_c >= MAX_AT )); then
         mode=2
       elif (( max_c <= OFF_AT )); then
         mode=0
       fi
       ;;
    2) # MAX
       if (( max_c <= BACK_FROM_MAX_AT )); then mode=1; fi
       ;;
  esac

  # Apply duty_cycle for current mode
  case "$mode" in
    0) dc="$OFF_DC" ;;
    1) dc="$MIN_ON_DC" ;;
    2) dc="$MAX_ON_DC" ;;
  esac

  echo "$dc" > "$PWM/duty_cycle"
  sleep 5
done
