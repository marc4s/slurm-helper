# .bashrc

# Source global definitions
if [ -f /etc/bashrc ]; then
	source /etc/bashrc
fi

# Uncomment the following line if you don't like systemctl's auto-paging feature:
# export SYSTEMD_PAGER=

# User specific aliases and functions




slurm-jobfile() {
  local jobid="$1"
  if [[ -z "$jobid" ]]; then
    echo "Usage: slurm-jobfile <jobid>" >&2
    return 1
  fi

  local info state cmd workdir script
  info="$(scontrol show job "$jobid" 2>/dev/null)" || {
    echo "Job $jobid not found." >&2
    return 1
  }

  state="$(awk -F= '/JobState=/{print $2; exit}' <<< "$info" | awk '{print $1}')"

  cmd="$(awk -F= '/Command=/{print $2; exit}' <<< "$info" | awk '{print $1}')"
  workdir="$(awk -F= '/WorkDir=/{print $2; exit}' <<< "$info" | awk '{print $1}')"

  if [[ "$cmd" == /* ]]; then
    script="$cmd"
  else
    script="${workdir}/${cmd}"
  fi

  if [[ ! -r "$script" ]]; then
    echo "Cannot read job file: $script" >&2
    return 1
  fi

  cat "$script"
}

slurm-jobpath() {
  local jobid="$1"
  [[ -z "$jobid" ]] && { echo "Usage: slurm-jobpath <jobid>" >&2; return 1; }

  local info cmd workdir
  info="$(scontrol show job "$jobid" 2>/dev/null)" || return 1
  cmd="$(awk -F= '/Command=/{print $2; exit}' <<< "$info" | awk '{print $1}')"
  workdir="$(awk -F= '/WorkDir=/{print $2; exit}' <<< "$info" | awk '{print $1}')"

  [[ "$cmd" == /* ]] && echo "$cmd" || echo "${workdir}/${cmd}"
}




#
##
###aliases for analyzing  caddy/vllm ...
##
#
#curl-stat: Shows HTTP status code, DNS/connect/TTFB/total time, and response body for any URL
alias curl-stat='curl -sS -o /tmp/curl_body.out -w "HTTP %{http_code} | DNS: %{time_namelookup}s | Connect: %{time_connect}s | TTFB: %{time_starttransfer}s | Total: %{time_total}s\n" && cat /tmp/curl_body.out; echo'

#curl-hdr: Prints only response headers and HTTP status code without downloading the body.
alias curl-hdr='curl -sS -D - -o /dev/null'

#Caddy Admin API Aliases
#Assumes Caddy's admin endpoint is at http://localhost:2019 (override CADDY_ADMIN if different).

#caddy-ping: Checks whether the Caddy Admin API responds and dumps the active config summary.
alias caddy-ping='curl -sf "${CADDY_ADMIN:-http://localhost:2019}/config/" | jq "{apps: (.apps | keys)}"'

#caddy-upstreams: Lists upstream health and status from Caddy's reverse-proxy admin endpoint (requires Caddy admin upstream metrics/endpoint enabled).
alias caddy-upstreams='curl -sS -w "\nHTTP %{http_code}\n" "${CADDY_ADMIN:-http://localhost:2019}/reverse_proxy/upstreams" | jq .'

#caddy-routes: Extracts HTTP server routes and upstreams from the live Caddy config.
alias caddy-routes='curl -sf "${CADDY_ADMIN:-http://localhost:2019}/config/apps/http/servers" | jq ".. | .routes? // empty"'

#
##
###vLLM Health & Inference Aliases
##
#
#Assumes VLLM_URL is set (for example export VLLM_URL="http://HOST/sj/USER/gemma-3-1b-it" or http://localhost:8000) and optionally VLLM_API_KEY if auth is enabled.

#vllm-health: Checks vLLM's /health endpoint with HTTP status and latency.

alias vllm-health='curl -sS -w "\nHTTP %{http_code} | Total: %{time_total}s\n" "${VLLM_URL:-http://localhost:8000}/health"'

#vllm-models: Queries /v1/models with bearer auth (if VLLM_API_KEY is set) and lists loaded model IDs and context lengths.
alias vllm-models='curl -sf -H "Authorization: Bearer ${VLLM_API_KEY:-none}" "${VLLM_URL:-http://localhost:8000}/v1/models" | jq ".data[] | {id, max_model_len, owned_by}"'

#vllm-metrics: Filters vLLM Prometheus /metrics output for KV cache usage and running/waiting request counts.
alias vllm-metrics='curl -sf "${VLLM_URL:-http://localhost:8000}/metrics" | grep -E "^(vllm:num_requests_|vllm:gpu_cache_usage_perc|vllm:time_to_first_token_seconds_count)"'

#vllm-probe: Sends a minimal /v1/chat/completions request (max_tokens: 5) and reports latency and finish reason.
alias vllm-probe='vllm_model() { local m="${1:-google/gemma-3-1b-it}"; curl -sS -w "\nHTTP %{http_code} | TTFB: %{time_starttransfer}s | Total: %{time_total}s\n" -H "Authorization: Bearer ${VLLM_API_KEY:-none}" -H "Content-Type: application/json" -d "{\"model\":\"${m}\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":5}" "${VLLM_URL:-http://localhost:8000}/v1/chat/completions"; }; vllm_model'

#
#
export CADDY_ADMIN="http://localhost:2019"
export CADDY_ADMIN="http://10.100.1.120:2019"
#export VLLM_URL="http://HOST/sj/schuetz/gemma-3-1b-it"
#export VLLM_API_KEY="sk-ca8784f1c4616c65994179d4c3ea7229da06b3596d5bbdbc9f10f5017480a4ab"
#export API_KEY="sk-ca8784f1c4616c65994179d4c3ea7229da06b3596d5bbdbc9f10f5017480a4ab"

#unregister  stale urls
#curl -s -X DELETE http://localhost:8080/service/model-schuetz-Qwen3-14B
#curl -s -X DELETE http://localhost:8080/service/model-schuetz-Devstral-Small-2-24B-Instruct-2512
#curl -s -X DELETE http://localhost:8080/service/model-schuetz-gemma-4-31B-it

# SLURM-Komfortfunktionen + TUI - Datei liegt mit auf ~
[ -f "$HOME/.slurm-helpers.bash" ] && . "$HOME/.slurm-helpers.bash"
