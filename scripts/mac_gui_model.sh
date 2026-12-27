#!/usr/bin/env bash
# The static model product includes AIManagerCore and its Zstandard objects.
swift build --jobs 2 --disable-sandbox --build-path "$build_path" --product SwitchAppModel
products_path="$(swift build --disable-sandbox --build-path "$build_path" --show-bin-path)"
model_flags=(
  -I "$products_path" -I "$products_path/Modules" "$products_path/libSwitchAppModel.a" -lsqlite3
  -I "$build_path/checkouts/zstd/lib"
  -Xcc "-fmodule-map-file=$repo_root/packages/core/Sources/CSQLite/module.modulemap"
)
