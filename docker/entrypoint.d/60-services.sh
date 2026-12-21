# Copyright 2026 DataRobot, Inc. and its affiliates.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# shellcheck shell=sh
# Start the web UI restart loop and resolve the model and base URL through hermes config set.
# Sourced by entrypoint.sh into its shell, so it shares the variables, functions and traps.

cd "$HERMES_HOME"

# hermes-webui runs backgrounded (nginx does too, started in 10-seed.sh), same pattern
# as the dr-sync push loop above -- the gateway below is what this script
# waits on, since ITS exit is what should end/restart the container. A crash in
# either background process costs the UI until the next boot, not the bot;
# each gets its own restart loop so a transient failure doesn't wedge it
# for the rest of the container's life.
#
# Explicit venv path (not relying on the `activate` above) because these
# are separate long-running processes, not sourced into this shell.
#
# The web UI keeps its state in $HERMES_HOME/webui, and sessions in memory: on
# a rollout's reload (entrypoint.sh) it is stopped while the state is
# replaced, and started again on the new state (webui_pause, webui_resume).
webui_pause_flag=/tmp/hermes-webui-paused
webui_pid_file=/tmp/hermes-webui.pid
rm -f "$webui_pause_flag" "$webui_pid_file"
(
    while true; do
        if [ ! -e "$webui_pause_flag" ]; then
            "$HERMES_PYTHON" /opt/hermes-webui/server.py &
            echo $! > "$webui_pid_file"
            wait $! || echo "[entrypoint] Warning: hermes-webui exited; restarting in 2s" >&2
        fi
        sleep 2
    done
) &

# Stops the web UI, within 10 s, and keeps it stopped until webui_resume.
webui_pause() {
    : > "$webui_pause_flag"
    webui_pid=$(cat "$webui_pid_file" 2>/dev/null) || return 0
    kill -TERM "$webui_pid" 2>/dev/null || return 0
    for _ in $(seq 50); do
        kill -0 "$webui_pid" 2>/dev/null || return 0
        sleep 0.2
    done
    kill -KILL "$webui_pid" 2>/dev/null || true
}

webui_resume() {
    rm -f "$webui_pause_flag"
}

boot_ready_wait() {
    boot_deadline=$(($(date +%s) + ${BOOT_READY_SECONDS:-120}))
    while [ "$(date +%s)" -lt "$boot_deadline" ]; do
        if curl -sf -o /dev/null --max-time 2 http://127.0.0.1:8643/health; then
            rm -f /tmp/hermes-booting
            return 0
        fi
        sleep 1
    done
    echo "[entrypoint] Warning: the gateway was not answering ${BOOT_READY_SECONDS:-120}s after boot; the readiness probe reaches it again" >&2
    rm -f /tmp/hermes-booting
}
boot_ready_wait &

# Hermes' own ${VAR} substitution in config.yaml resolves correctly for a
# fresh `hermes config get` read, but NOT for the long-running gateway's
# conversation loop -- verified 2026-08-24: a live chat completion kept
# sending the literal string "${LLM_MODEL}" upstream, 404ing against the
# DataRobot LLM gateway, even though `hermes config get model` showed it
# fully resolved. custom_providers[].base_url isn't templated at all: it's
# a plain literal that never tracked LLM_BASE_URL to begin with.
# HERMES_MODEL -- Hermes' own documented process-level model override --
# doesn't reach this path either; the docs scope it to the cron scheduler
# only, and it was verified not to affect gateway chat completions.
# Resolve both through Hermes' own `config set` instead, so LLM_MODEL/
# LLM_BASE_URL still fully control this at every boot with zero commits to
# config.yaml -- just resolved by us instead of Hermes' broken templating.
# LLM_API_KEY is deliberately untouched here: its ${VAR} substitution and
# custom_providers[].key_env both provably work already.
hermes config set model.default "$LLM_MODEL" >&2
hermes config set custom_providers.0.base_url "$LLM_BASE_URL" >&2
