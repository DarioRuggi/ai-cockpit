#!/usr/bin/env bash
# llm_duo.sh - make two local models work together.
#
# The models never talk to each other directly. This script sits between
# them: it takes the answer of one server and sends it to the other one as
# a new request. Both servers must speak the OpenAI chat API, which is what
# llama-server (see llm_lanes.sh), LocalAI and Ollama's /v1 endpoint do.
#
# Usage:
#   llm_duo.sh [options] "your question or topic"
#
# Modes (-m):
#   relay   A answers, B post-processes A's answer (default instruction:
#           summarize in three bullets; change it with -i).
#   review  A answers, B reviews the answer for mistakes, A rewrites it.
#           Good pair: big model on the GPU as A, small CPU model as B.
#   chat    A and B talk to each other about the topic for -r rounds.
#
# Options:
#   -a URL   server for model A       (default: http://127.0.0.1:8080)
#   -b URL   server for model B       (default: http://127.0.0.1:8090)
#   -m MODE  relay | review | chat    (default: relay)
#   -r N     rounds for chat mode     (default: 3)
#   -i TEXT  instruction for B in relay mode
#   -t NUM   temperature              (default: 0.7)
#   -n NUM   max tokens per reply     (default: 1500; thinking models need room)
#   -T SECS  timeout per request      (default: 600)
#   -q       turn thinking off for models that support it (sends
#            chat_template_kwargs enable_thinking=false with each request)
#   -h       this help
#
# Needs: bash, curl, jq, awk.
#
# Examples:
#   llm_duo.sh -m review "Explain what a mutex is in two paragraphs."
#   llm_duo.sh -m chat -r 4 "Should a hobby project use a database or plain files?"
#   llm_duo.sh -m relay -i "Translate to Spanish." "Write a short welcome note."

set -u

A_URL="http://127.0.0.1:8080"
B_URL="http://127.0.0.1:8090"
MODE="relay"
ROUNDS=3
INSTR="Summarize the text below in three short bullet points."
TEMP="0.7"
MAXTOK=1500
TIMEOUT=600
NOTHINK=0
KWARGS="{}"

usage() { sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while getopts "a:b:m:r:i:t:n:T:qh" opt; do
  case "$opt" in
    a) A_URL="$OPTARG" ;;  b) B_URL="$OPTARG" ;;  m) MODE="$OPTARG" ;;
    r) ROUNDS="$OPTARG" ;; i) INSTR="$OPTARG" ;;   t) TEMP="$OPTARG" ;;
    n) MAXTOK="$OPTARG" ;; T) TIMEOUT="$OPTARG" ;; q) NOTHINK=1 ;;
    h) usage 0 ;;          *) usage 1 ;;
  esac
done
shift $((OPTIND - 1))
[ "$NOTHINK" -eq 1 ] && KWARGS='{"enable_thinking":false}'
PROMPT="${*:-}"
[ -n "$PROMPT" ] || usage 1
command -v jq >/dev/null 2>&1 || { echo "jq is required (sudo nala install jq)" >&2; exit 1; }

# strip_think: remove <think> ... </think> blocks (also across lines) and
# leading blank lines, so reasoning models do not leak their notes.
strip_think() {
  awk '
    { line = $0
      while (1) {
        if (skip) {
          i = index(line, "</think>")
          if (i == 0) { line = ""; break }
          line = substr(line, i + 8); skip = 0
        } else {
          i = index(line, "<think>")
          if (i == 0) break
          out = out substr(line, 1, i - 1); line = substr(line, i + 7); skip = 1
        }
      }
      print out line; out = ""
    }' | sed '/./,$!d'
}

# msgs ROLE TEXT -> JSON array with one message
msgs() { jq -nc --arg r "$1" --arg c "$2" '[{role:$r,content:$c}]'; }
# add JSON ROLE TEXT -> JSON array with the message appended
add() { printf '%s' "$1" | jq -c --arg r "$2" --arg c "$3" '. + [{role:$r,content:$c}]'; }
# nt TEXT -> TEXT (kept so every prompt goes through one place; thinking is
# switched off with a request field, not with extra words in the prompt)
nt() { printf '%s' "$1"; }

# ask URL MESSAGES_JSON -> prints the assistant reply, exit 1 on failure
ask() {
  local body out text
  body="$(jq -nc --argjson m "$2" --argjson t "$TEMP" --argjson n "$MAXTOK" --argjson k "$KWARGS" \
    '{model:"local",messages:$m,temperature:$t,max_tokens:$n,stream:false,chat_template_kwargs:$k}')"
  out="$(curl -sS -m "$TIMEOUT" -H 'Content-Type: application/json' -d "$body" "$1/v1/chat/completions" 2>&1)" \
    || { echo "request to $1 failed: $out" >&2; return 1; }
  text="$(printf '%s' "$out" | jq -r '.choices[0].message.content // empty' 2>/dev/null)"
  if [ -z "$text" ]; then
    # a thinking model can spend every token on its notes and leave the answer empty
    if [ "$(printf '%s' "$out" | jq -r '.choices[0].finish_reason // empty' 2>/dev/null)" = "length" ]; then
      echo "$1 ran out of tokens while thinking. Use -q to turn thinking off, or raise -n." >&2
    else
      echo "no answer from $1: $(printf '%s' "$out" | head -c 300)" >&2
    fi
    return 1
  fi
  printf '%s\n' "$text" | strip_think
}

hr() { printf '\n===== %s =====\n' "$1"; }

case "$MODE" in
  relay)
    hr "A"; ANS="$(ask "$A_URL" "$(msgs user "$(nt "$PROMPT")")")" || exit 1; echo "$ANS"
    hr "B ($INSTR)"
    M="$(msgs system "$INSTR")"; M="$(add "$M" user "$(nt "$ANS")")"
    ask "$B_URL" "$M" || exit 1
    ;;
  review)
    hr "A: first answer"; ANS="$(ask "$A_URL" "$(msgs user "$(nt "$PROMPT")")")" || exit 1; echo "$ANS"
    hr "B: review"
    M="$(msgs system "You are a strict reviewer. List concrete mistakes, gaps or unclear parts of the answer. Be brief. If it is fine, say OK.")"
    M="$(add "$M" user "$(nt "Question: $PROMPT

Answer: $ANS")")"
    REV="$(ask "$B_URL" "$M")" || exit 1; echo "$REV"
    hr "A: revised answer"
    M="$(msgs user "$(nt "$PROMPT")")"; M="$(add "$M" assistant "$ANS")"
    M="$(add "$M" user "$(nt "A reviewer wrote this feedback:
$REV

Rewrite your answer and fix the problems. If the feedback says OK, repeat your answer.")")"
    ask "$A_URL" "$M" || exit 1
    ;;
  chat)
    # each side keeps its own history; A speaks first
    HA="$(msgs system "You are Alice. You are talking with Bob about a topic. Reply in at most four sentences and move the discussion forward.")"
    HB="$(msgs system "You are Bob. You are talking with Alice about a topic. Reply in at most four sentences and move the discussion forward.")"
    HA="$(add "$HA" user "$(nt "Topic: $PROMPT. Please start the conversation.")")"
    r=1
    while [ "$r" -le "$ROUNDS" ]; do
      hr "Round $r - A"; a="$(ask "$A_URL" "$HA")" || exit 1; echo "$a"
      HA="$(add "$HA" assistant "$a")"; HB="$(add "$HB" user "$(nt "$a")")"
      hr "Round $r - B"; b="$(ask "$B_URL" "$HB")" || exit 1; echo "$b"
      HB="$(add "$HB" assistant "$b")"; HA="$(add "$HA" user "$(nt "$b")")"
      r=$((r + 1))
    done
    ;;
  *) echo "unknown mode '$MODE'" >&2; usage 1 ;;
esac
