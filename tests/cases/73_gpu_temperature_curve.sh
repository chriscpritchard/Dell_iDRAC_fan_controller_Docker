#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

function configure_GPU_command_mocks() {
  export MOCK_SENSORS_OUTPUT=""
  export MOCK_INTEL_GPU_TOP_OUTPUT="${MOCK_INTEL_GPU_TOP_OUTPUT:-}"
  export MOCK_NVIDIA_SMI_OUTPUT="${MOCK_NVIDIA_SMI_OUTPUT:-}"
  export MOCK_NVIDIA_SMI_SECOND_OUTPUT="${MOCK_NVIDIA_SMI_SECOND_OUTPUT:-}"
  export MOCK_NVIDIA_SMI_SECOND_OUTPUT_SET="${MOCK_NVIDIA_SMI_SECOND_OUTPUT_SET:-false}"
  export MOCK_NVIDIA_SMI_SWITCH_AFTER_CALLS="${MOCK_NVIDIA_SMI_SWITCH_AFTER_CALLS:-1}"
  export MOCK_ROCM_SMI_OUTPUT="${MOCK_ROCM_SMI_OUTPUT:-}"
  export MOCK_GPU_COMMAND_CALL_LOG="$TEST_TEMPORARY_DIRECTORY/gpu_command_calls.log"
  : > "$MOCK_GPU_COMMAND_CALL_LOG"

  local -r MOCK_BIN_DIRECTORY="$TEST_TEMPORARY_DIRECTORY/gpu_mock_bin"
  mkdir -p "$MOCK_BIN_DIRECTORY"
  cat > "$MOCK_BIN_DIRECTORY/intel_gpu_top" <<'MOCK'
#!/bin/bash
printf 'intel_gpu_top %s\n' "$*" >> "$MOCK_GPU_COMMAND_CALL_LOG"
[ "$1" == "-L" ] || exit 1
printf '%b' "$MOCK_INTEL_GPU_TOP_OUTPUT"
MOCK
  cat > "$MOCK_BIN_DIRECTORY/nvidia-smi" <<'MOCK'
#!/bin/bash
printf 'nvidia-smi %s\n' "$*" >> "$MOCK_GPU_COMMAND_CALL_LOG"
CALL_NUMBER=$(grep -c '^nvidia-smi ' "$MOCK_GPU_COMMAND_CALL_LOG")
if [ "$MOCK_NVIDIA_SMI_SECOND_OUTPUT_SET" == "true" ] && [ "$CALL_NUMBER" -gt "$MOCK_NVIDIA_SMI_SWITCH_AFTER_CALLS" ]; then
  printf '%b' "$MOCK_NVIDIA_SMI_SECOND_OUTPUT"
else
  printf '%b' "$MOCK_NVIDIA_SMI_OUTPUT"
fi
MOCK
  cat > "$MOCK_BIN_DIRECTORY/rocm-smi" <<'MOCK'
#!/bin/bash
printf 'rocm-smi %s\n' "$*" >> "$MOCK_GPU_COMMAND_CALL_LOG"
[ "$1" == "--showtemp" ] || exit 1
printf '%b' "$MOCK_ROCM_SMI_OUTPUT"
MOCK
  chmod +x "$MOCK_BIN_DIRECTORY/intel_gpu_top" "$MOCK_BIN_DIRECTORY/nvidia-smi" "$MOCK_BIN_DIRECTORY/rocm-smi"
  PATH="$MOCK_BIN_DIRECTORY:$PATH"
  export PATH
}

function given_an_intel_GPU_and_sensor_output() {
  export MOCK_INTEL_GPU_TOP_OUTPUT="$1"
  export MOCK_SENSORS_OUTPUT="$2"
}

function allow_GPU_monitoring_in_the_controller() {
  build_throwaway_controller_repository \
    "is_this_container_running_on_the_controlled_server() { return 0; }"
}

function configure_GPU_curve() {
  export HIGH_GPU_FAN_SPEED="${1:-70}"
  export GPU_TEMPERATURE_THRESHOLD="${2:-80}"
  export GPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION="${3:-40}"
}

function test_intel_temperature_is_read_from_sensors_only_when_intel_gpu_top_finds_a_card() {
  configure_GPU_command_mocks
  export MOCK_SENSORS_OUTPUT=$'i915-pci-0000\nAdapter: PCI adapter\ntemp1_input: 65.900\n'
  local -r NO_CARD_DATA=$(retrieve_GPU_temperatures)
  assert_empty "$NO_CARD_DATA" "lm-sensors alone must not make an Intel GPU count as detected"

  given_an_intel_GPU_and_sensor_output \
    $'Devices:\n  0: Intel(R) UHD Graphics\n' \
    $'i915-pci-0000\nAdapter: PCI adapter\ntemp1_input: 65.900\n'
  local -r GPU_DATA=$(retrieve_GPU_temperatures)

  assert_equals "intel:i915-pci-0000 65" "$GPU_DATA"
  update_GPU_temperature_readings "$GPU_DATA"
  assert_equals "65" "$(hottest_detected_GPU_temperature)"
}

function test_an_intel_GPU_detected_without_a_temperature_fails_safe_until_sensors_reports_it() {
  configure_GPU_command_mocks
  given_an_intel_GPU_and_sensor_output $'0: Intel(R) UHD Graphics\n' $'i915-pci-0000\nAdapter: PCI adapter\n'
  local -r UNREADABLE_GPU_DATA=$(retrieve_GPU_temperatures)
  assert_equals "intel:unavailable -" "$UNREADABLE_GPU_DATA"
  if update_GPU_temperature_readings "$UNREADABLE_GPU_DATA"; then
    fail "an identified Intel GPU without a temperature must be unsafe"
  else
    pass
  fi

  export MOCK_SENSORS_OUTPUT=$'i915-pci-0000\nAdapter: PCI adapter\ntemp1_input: 46.000\n'
  local -r READABLE_GPU_DATA=$(retrieve_GPU_temperatures)
  if update_GPU_temperature_readings "$READABLE_GPU_DATA"; then
    pass
  else
    fail "a later valid Intel temperature should replace the unavailable placeholder"
  fi
  assert_equals "46" "$(hottest_detected_GPU_temperature)"
}

function test_nvidia_and_amd_temperatures_are_integer_degrees_and_all_devices_are_retained() {
  configure_GPU_command_mocks
  export MOCK_NVIDIA_SMI_OUTPUT=$'0, 72\n1, 53\n'
  export MOCK_ROCM_SMI_OUTPUT=$'GPU[0] : Temperature (Sensor edge) (C): 47.0\nGPU[0] : Temperature (Sensor junction) (C): 58.9\nGPU[1] : Temperature (Sensor edge) (C): 43.1\n'
  local -r GPU_DATA=$(retrieve_GPU_temperatures)

  assert_equals $'amd:GPU[0] 58\namd:GPU[1] 43\nnvidia:0 72\nnvidia:1 53' "$GPU_DATA"
  update_GPU_temperature_readings "$GPU_DATA"
  assert_equals "72" "$(hottest_detected_GPU_temperature)"
}

function test_a_previously_detected_GPU_missing_from_the_next_reading_fails_safe() {
  configure_GPU_command_mocks
  DETECTED_GPU_IDENTIFIERS=()
  update_GPU_temperature_readings $'nvidia:0 72\nnvidia:1 53'
  assert_equals "2" "${#DETECTED_GPU_IDENTIFIERS[@]}"

  if update_GPU_temperature_readings "nvidia:0 74"; then
    fail "a missing GPU must be reported as an unsafe reading"
  else
    pass
  fi
  assert_equals "false" "$GPU_TEMPERATURE_READINGS_VALID"
}

function test_the_shared_curve_calculation_keeps_cpu_and_GPU_thresholds_independent() {
  configure_GPU_command_mocks
  DECIMAL_FAN_SPEED=10
  DECIMAL_HIGH_FAN_SPEED=50
  CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION=30
  CPU_TEMPERATURE_THRESHOLD=70
  DECIMAL_HIGH_GPU_FAN_SPEED=70
  GPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION=40
  GPU_TEMPERATURE_THRESHOLD=80

  assert_equals "30" "$(compute_interpolated_fan_speed 50)"
  assert_equals "55" "$(compute_interpolated_GPU_fan_speed 70)"
  assert_equals "10" "$(compute_interpolated_GPU_fan_speed invalid)"
}

function test_a_configured_GPU_curve_applies_the_higher_of_the_CPU_and_GPU_speeds() {
  configure_GPU_command_mocks
  export MOCK_NVIDIA_SMI_OUTPUT=$'0, 70\n'
  simulate_server "PowerEdge R730xd" --cpus 1 --cpu-temperatures "50"
  export FAN_SPEED=10
  export HIGH_FAN_SPEED=50
  export CPU_TEMPERATURE_THRESHOLD=70
  export CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION=30
  configure_GPU_curve 70 80 40
  allow_GPU_monitoring_in_the_controller

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "GPU fan curve: Enabled"
  assert_contains "$OUTPUT" "User interpolated fan profile (55%)"
  assert_contains "$OUTPUT" "GPU 70°C"
  assert_equals "1" "$(count_ipmitool_calls_matching "$FAN_SPEED_COMMAND 0x37")" \
    "the GPU request of 55% must win over the CPU request of 30%"
}

function test_the_CPU_curve_wins_when_it_requests_the_higher_speed() {
  configure_GPU_command_mocks
  export MOCK_NVIDIA_SMI_OUTPUT=$'0, 50\n'
  simulate_server "PowerEdge R730xd" --cpus 1 --cpu-temperatures "64"
  export FAN_SPEED=10
  export HIGH_FAN_SPEED=70
  export CPU_TEMPERATURE_THRESHOLD=70
  export CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION=30
  configure_GPU_curve 80 80 40
  allow_GPU_monitoring_in_the_controller

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "User interpolated fan profile (61%)"
  assert_equals "1" "$(count_ipmitool_calls_matching "$FAN_SPEED_COMMAND 0x3d")" \
    "the CPU request of 61% must win over the GPU request of 27%"
}

function test_a_GPU_that_stops_reporting_hands_control_back_to_Dell() {
  configure_GPU_command_mocks
  export MOCK_NVIDIA_SMI_OUTPUT=$'0, 72\n'
  export MOCK_NVIDIA_SMI_SECOND_OUTPUT_SET=true
  export MOCK_NVIDIA_SMI_SECOND_OUTPUT=$'0, N/A\n'
  export MOCK_NVIDIA_SMI_SWITCH_AFTER_CALLS=1
  simulate_server "PowerEdge R730xd" --cpus 1 --cpu-temperatures "45"
  configure_GPU_curve 70 80 40
  allow_GPU_monitoring_in_the_controller

  local -r OUTPUT=$(run_controller "$CONTROLLER_TEMPERATURE_LINE_PATTERN" 2)

  assert_contains "$OUTPUT" "GPU temperature could not be read"
  assert_contains "$OUTPUT" "Dell default dynamic fan control profile applied for safety"
  assert_equals "1" "$(count_ipmitool_calls_matching "raw 0x30 0x30 0x01 0x00")" \
    "a detected GPU that stops reporting must trigger Dell's default profile"
}

function test_a_configured_GPU_curve_without_detected_GPUs_does_not_break_CPU_control() {
  configure_GPU_command_mocks
  simulate_server "PowerEdge R730xd" --cpus 1 --cpu-temperatures "45"
  configure_GPU_curve
  allow_GPU_monitoring_in_the_controller

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "GPU temperature unavailable (no supported GPU detected)"
  assert_contains "$OUTPUT" "User static fan control profile"
  assert_not_contains "$OUTPUT" "GPU temperature could not be read"
}

function test_a_GPU_curve_with_an_unverifiable_remote_host_is_disabled() {
  configure_GPU_command_mocks
  simulate_server "PowerEdge R730xd" --cpus 1 --cpu-temperatures "45"
  configure_GPU_curve

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "GPU fan curve is disabled because"
  assert_contains "$OUTPUT" "GPU fan curve: Disabled"
  assert_equals "0" "$(grep -c 'nvidia-smi' "$MOCK_GPU_COMMAND_CALL_LOG" 2>/dev/null || true)" \
    "the unverified host's GPU must not influence the remote server"
}

function test_an_invalid_GPU_threshold_refuses_to_start() {
  configure_GPU_command_mocks
  simulate_server "PowerEdge R730xd" --cpus 1 --cpu-temperatures "45"
  configure_GPU_curve 70 130 40

  local -r OUTPUT=$(run_controller)

  assert_contains "$OUTPUT" "Invalid configuration, the container will not start"
  assert_contains "$OUTPUT" "GPU_TEMPERATURE_THRESHOLD"
}
