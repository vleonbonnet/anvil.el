#!/usr/bin/env bash
# anvil-stdio-fake-emacsclient.sh - emacsclient standing in for Emacs
#
# The stdio bridge tests copy this script as `emacsclient', its first
# line naming their bash, and run the bridge with it first on PATH.
# It answers the JSON-RPC request in the expression the bridge passes
# with -e: a request with an id gets an empty result (a list for
# tools/list and resources/list), method "fail" gets an Emacs error,
# and a notification gets nothing.  The first call waits
# FAKE_FIRST_DELAY seconds, so that the input sent with it is waiting
# for the bridge once it answers.  FAKE_BASE64 and FAKE_SLEEP name the
# programs it uses, so that it runs on a PATH holding no other.  Each
# call appends "emacsclient" to `calls', the request to `requests' and
# the expression to `expressions', beside the script.  With
# FAKE_TOOLS_COUNTS, counts separated by spaces, a reply to an
# expression asking for the tool list's count begins with it, as
# Anvil's does: the Nth call answers the Nth count, and later calls
# the last.  With FAKE_TOOLS_FILE too, a count line asked to name the
# file holding the count names that one after a tab, as
# `anvil-server-tools-line' does.

dir=${0%/*}
printf 'emacsclient\n' >>"$dir/calls"
expr=
while [ $# -gt 0 ]; do
	if [ "$1" = -e ]; then
		expr=$2
		break
	fi
	shift
done
printf '%s\n' "$expr" >>"$dir/expressions"
b64=${expr#*base64-decode-string \"}
b64=${b64%%\"*}
req=$(printf '%s' "$b64" | "$FAKE_BASE64" -d)
printf '%s\n' "$req" >>"$dir/requests"
if [ ! -e "$dir/answered" ]; then
	: >"$dir/answered"
	if [ "${FAKE_FIRST_DELAY:-0}" != 0 ]; then
		"$FAKE_SLEEP" "$FAKE_FIRST_DELAY"
	fi
fi
count_line=
if [ -n "${FAKE_TOOLS_COUNTS:-}" ] && [[ $expr == *anvil-server-tools-generation* ]]; then
	read -r -a counts <<<"$FAKE_TOOLS_COUNTS"
	n=0
	while IFS= read -r _; do
		n=$((n + 1))
	done <"$dir/calls"
	if [ "$n" -gt "${#counts[@]}" ]; then
		n=${#counts[@]}
	fi
	count_line="anvil-tools:${counts[n - 1]}"
	if [ -n "${FAKE_TOOLS_FILE:-}" ] && [[ $expr == *'(anvil-server-tools-line "'*'" t)'* ]]; then
		count_line+=$'\t'"$FAKE_TOOLS_FILE"
	fi
	count_line+=$'\n'
fi
id=
re='"id":(-?[0-9]+|"[^"]*")'
if [[ $req =~ $re ]]; then
	id=${BASH_REMATCH[1]}
fi
if [ -z "$id" ]; then
	if [ -n "$count_line" ]; then
		enc=$(printf '%s' "$count_line" | "$FAKE_BASE64")
		printf '"%s"\n' "${enc//$'\n'/}"
	else
		printf '""\n'
	fi
	exit 0
fi
case $req in
*'"method":"tools/list"'*) result='{"tools":[]}' ;;
*'"method":"resources/list"'*) result='{"resources":[]}' ;;
*'"method":"fail"'*)
	printf '*ERROR*: The request failed\n' >&2
	exit 1
	;;
*) result='{}' ;;
esac
enc=$(printf '%s{"jsonrpc":"2.0","id":%s,"result":%s}' "$count_line" "$id" "$result" | "$FAKE_BASE64")
printf '"%s"\n' "${enc//$'\n'/}"
