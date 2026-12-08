#!/usr/bin/env bash
set -euo pipefail

zip_path=$(realpath "${1:?Pass the release zip path}")
port=${2:-9300}
tests_port=${3:-9301}
plugin_name=vk-add-fonts-for-block-editor
work_dir=$(mktemp -d)
plugin_dir="$work_dir/$plugin_name"
mkdir -p "$plugin_dir"

cleanup() {
  if [[ -f "$work_dir/.wp-env.json" ]]; then
    (cd "$work_dir" && npx --yes --package @wordpress/env@12.3.0 wp-env destroy --force) || true
  fi
  rm -rf "$work_dir"
}
trap cleanup EXIT

# Check the archive before WordPress can mask missing files.
unzip -q "$zip_path" -d "$plugin_dir"
test -f "$plugin_dir/$plugin_name.php"
test -f "$plugin_dir/vendor/autoload.php"

cat > "$work_dir/.wp-env.json" <<EOF_CONFIG
{
  "plugins": ["$plugin_dir"],
  "testsEnvironment": false,
  "config": {
    "WP_DEBUG": true,
    "WP_DEBUG_LOG": true,
    "WP_DEBUG_DISPLAY": true
  }
}
EOF_CONFIG
cat > "$work_dir/.wp-env.override.json" <<EOF_OVERRIDE
{"port": $port, "testsPort": $tests_port}
EOF_OVERRIDE

# Activate the packaged plugin and verify its registered state.
(cd "$work_dir" && npx --yes --package @wordpress/env@12.3.0 wp-env start)
(cd "$work_dir" && npx --yes --package @wordpress/env@12.3.0 wp-env run cli wp plugin activate "$plugin_name")
(cd "$work_dir" && npx --yes --package @wordpress/env@12.3.0 wp-env run cli wp plugin is-active "$plugin_name")

base_url="http://localhost:$port"
cookie_file="$work_dir/cookies.txt"
login_page="$work_dir/login.html"
curl --fail --silent --show-error --cookie-jar "$cookie_file" --data-urlencode 'log=admin' --data-urlencode 'pwd=password' --data-urlencode 'wp-submit=Log In' --data-urlencode "redirect_to=$base_url/wp-admin/" "$base_url/wp-login.php" -o "$login_page"
grep -q 'wordpress_logged_in_' "$cookie_file" || { echo 'Administrator login failed' >&2; exit 1; }

# A real administrator session must open each page without visible PHP errors.
for page in /wp-admin/ /wp-admin/post-new.php /; do
  response_file="$work_dir/response.html"
  status=$(curl --silent --show-error --location --cookie "$cookie_file" --write-out '%{http_code}' --output "$response_file" "$base_url$page")
  test "$status" = 200 || { echo "Unexpected HTTP $status at $page" >&2; exit 1; }
  if grep -Eiq 'Fatal error|Warning:|Parse error|Notice:|Deprecated:' "$response_file"; then
    echo "PHP error shown at $page" >&2
    exit 1
  fi
  if [[ "$page" = /wp-admin/ ]] && grep -q '更新に必要なファイルが見つからない' "$response_file"; then
    echo 'Missing update files notice shown' >&2
    exit 1
  fi
done

# wp-env may log warnings even when WordPress hides them from the browser.
if (cd "$work_dir" && npx --yes --package @wordpress/env@12.3.0 wp-env run cli sh -c 'test ! -f /var/www/html/wp-content/debug.log || ! grep -Ei "PHP (Fatal error|Warning|Parse error)" /var/www/html/wp-content/debug.log'); then
  echo 'Release smoke test passed'
else
  echo 'PHP error found in debug.log' >&2
  exit 1
fi
