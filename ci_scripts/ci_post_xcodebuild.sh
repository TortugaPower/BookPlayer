#!/bin/sh

set -e

# Sentry CLI v4 (`sentry`), pinned and installed into this directory. https://sentry.io/get-cli/ moved to v4 on its own
# in December 2026 and broke the v3 call that was here, so the version changes only on purpose. The flags keep the
# installer from editing shell files and installing completions and agent skills on the build machine.
SENTRY_CLI_PIN="4.8.0"
SENTRY_BIN="$PWD/sentry"

if [ ! -x "$SENTRY_BIN" ]; then
    echo "Installing Sentry CLI $SENTRY_CLI_PIN"
    curl -fsSL https://cli.sentry.dev/install \
        | SENTRY_VERSION="$SENTRY_CLI_PIN" SENTRY_INSTALL_DIR="$PWD" SENTRY_CLI_NO_TELEMETRY=1 \
            bash -s -- --no-modify-path --no-completions --no-agent-skills
fi

echo "Uploading dSYM to Sentry"

# The token comes from SENTRY_AUTH_TOKEN (v4 has no --auth-token). --no-wait: in CI, v4 otherwise waits up to five
# minutes for Sentry to finish processing the upload.
"$SENTRY_BIN" debug-files upload --org tortuga-power --project bookplayer --no-wait "$CI_ARCHIVE_PATH"

# Release archives only: a build of another branch would claim commits that aren't its own. It's
# metadata, so a failure here warns instead of failing the build (and with it the upload).
if [ "$CI_XCODEBUILD_ACTION" = "archive" ] && [[ "$CI_BRANCH" == release-* ]]; then
    echo "Attaching commits to the Sentry release"
    python3 -I "$(dirname "$0")/sentry_release_commits.py" --archive "$CI_ARCHIVE_PATH" --build "$CI_BUILD_NUMBER" \
        --head "$CI_COMMIT" --repo TortugaPower/BookPlayer --project bookplayer \
        || echo "warning: couldn't attach the commits to the Sentry release"
fi
