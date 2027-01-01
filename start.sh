#!/bin/bash
source .env
if [[ $1 != "--no-tor" ]]; then
    wget https://check.torproject.org/torbulkexitlist -O lib/torbulkexitlist
fi

# Compiled CSS is committed, so servers don't need sass. Development watches
# the sources instead; gzip_static is off there, so no stale .gz is served.
if [[ "$LAPIS_ENVIRONMENT" == 'development' ]]; then
    sass --watch static/scss/:static/style/compiled/ --style compressed &
fi
# The lapis command from the project's rocks (bin/install-rocks).
export PATH="$PWD/lua_modules/bin:$PATH"
authbind --deep lapis server $LAPIS_ENVIRONMENT
