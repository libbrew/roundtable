#!/bin/zsh
# End-to-end checks: real engine + real `claude` CLI, with a stand-in API. Uses throwaway folders, no account and no usage.
cd "${0:h}/.." && swift build --scratch-path "$HOME/Library/Caches/Roundtable-build" 2>&1 | grep -E 'error|warning:|Build' 
BUILD="$HOME/Library/Caches/Roundtable-build"; T=$(mktemp -d); CLAUDE=$(readlink -f "$(whence -p claude || echo ~/.local/bin/claude)")
port=18700; pids=()
for s in ${=ONLY:-debate build deny tools memory guard outside long modes network mixed reach undo retry import connect noclaude aloud private offline}; do
  port=$((port+1)); h=$T/$s; mkdir -p $h/.local/bin $h/project; ln -s "$CLAUDE" $h/.local/bin/claude; ln -s "$PWD/scripts/fake_codex.py" $h/.local/bin/codex
  if [[ $s == connect || $s == noclaude ]]; then touch $h/connect.log; python3 scripts/mock_connect.py $((port+100)) $h/connect.log & pids+=($!); fi
  if [[ $s == noclaude ]]; then rm $h/.local/bin/claude; fi
  if [[ $s != offline ]]; then python3 scripts/mock_api.py $port $h/api.log 0 $h/project & pids+=($!); fi
done
echo "{\"mcpServers\":{\"local-test\":{\"type\":\"stdio\",\"command\":\"python3\",\"args\":[\"$PWD/scripts/test_tool.py\"]}}}" > $T/tools/.claude.json
cp $T/tools/.claude.json $T/connect/.claude.json
# A connector the agent can really see, so the test proves Roundtable refuses it rather than that it's missing.
sed 's/local-test/claude_ai_Fake/' $T/tools/.claude.json > $T/guard/.claude.json
sleep 0.5; port=18700; runs=(); names=()
for s in ${=ONLY:-debate build deny tools memory guard outside long modes network mixed reach undo retry import connect noclaude aloud private offline}; do
  port=$((port+1)); h=$T/$s
  ROUNDTABLE_TEST_NO_CLAUDE=$([[ $s == noclaude ]] && echo 1) HOME=$h CFFIXED_USER_HOME=$h ROUNDTABLE_HOME=$h/data ROUNDTABLE_TEST_BASE_URL=http://127.0.0.1:$port ROUNDTABLE_TEST_OLLAMA=http://127.0.0.1:$port ROUNDTABLE_TEST_CONNECT=http://127.0.0.1:$((port+100)) ROUNDTABLE_TEST_KEY=testkey SECRET_THING=DONTLEAK CLAUDECODE=1 \
    "$BUILD"/debug/EngineCheck $s $h/project > $h/out.txt 2>&1 & runs+=($!); names+=($s)
done
bad=0; for i in {1..$#runs}; do wait $runs[i]; c=$?; cat $T/$names[i]/out.txt; if ((c)); then bad=1; echo "ENDED BADLY [$names[i]] with code $c"; fi; done
kill $pids; echo "logs: $T"; exit $bad
