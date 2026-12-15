#!/bin/sh
set -eu

game_dir=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
schema_dir=${1:-"$game_dir/schema"}
out_file=${2:-"$game_dir/src/lualib/player/save_schema.lua"}
orm_tools="$game_dir/../game_sdk/3rd/mongodb-orm/tools"

lua_bin=${LUA:-}
if [ -z "$lua_bin" ]; then
    if [ -x "$game_dir/../skynet_base/bin/lua" ]; then
        lua_bin="$game_dir/../skynet_base/bin/lua"
    else
        lua_bin="lua"
    fi
fi

tmp_dir=$(mktemp -d)
cleanup() {
    rm -rf "$tmp_dir"
}
trap cleanup EXIT INT TERM

"$lua_bin" "$orm_tools/proto2lua.lua" "$tmp_dir/schema_define.lua" "$schema_dir" >/dev/null
(
    cd "$tmp_dir"
    "$lua_bin" "$orm_tools/gen_schema.lua" "$tmp_dir/save_schema.lua" "schema_define.lua" >/dev/null
)

mkdir -p "$(dirname "$out_file")"
mv "$tmp_dir/save_schema.lua" "$out_file"
