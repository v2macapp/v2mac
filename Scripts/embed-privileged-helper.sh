#!/bin/bash
# Xcode build phase: embed the root daemon, which the app installs with `HelperInstaller`.
set -euo pipefail

SERVICE="$PRODUCT_BUNDLE_IDENTIFIER.privileged"
CONTENTS="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
TOOLS="$CONTENTS/Library/HelperTools"
mkdir -p "$TOOLS"
cp -f "$BUILT_PRODUCTS_DIR/V2MacPrivilegedHelper" "$TOOLS/V2MacPrivilegedHelper"
/usr/bin/codesign --force --options runtime --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --identifier "$SERVICE" "$TOOLS/V2MacPrivilegedHelper"
