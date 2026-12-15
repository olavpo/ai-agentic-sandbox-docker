#!/bin/bash
# Install two Finder Quick Actions (Services) that start a background Claude
# Code session in the selected folder:
#   "Claude Session Here"          host session (claude --bg)
#   "Claude Sandbox Session Here"  Docker sandbox session (sbx bg)
# Also links claude-here into ~/.local/bin.
#
#   finder/install.sh             install
#   finder/install.sh --uninstall remove both Quick Actions and the link
#
# SERVICES_DIR overrides the target folder (used by the tests).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICES_DIR="${SERVICES_DIR:-$HOME/Library/Services}"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"

NAMES=("Claude Session Here" "Claude Sandbox Session Here")
ARGS=("" "--sandbox ")

if [[ "${1:-}" == "--uninstall" ]]; then
    for n in "${NAMES[@]}"; do
        rm -rf "$SERVICES_DIR/$n.workflow"
        /usr/libexec/PlistBuddy -c \
            "Delete :NSServicesStatus:(null) - $n - runWorkflowAsService" \
            "$HOME/Library/Preferences/pbs.plist" >/dev/null 2>&1 || true
    done
    [[ -L "$BIN_DIR/claude-here" ]] && rm "$BIN_DIR/claude-here"
    /System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true
    echo "Removed the Quick Actions and the claude-here link."
    exit 0
fi

mkdir -p "$BIN_DIR" "$SERVICES_DIR"
ln -sf "$HERE/claude-here" "$BIN_DIR/claude-here"

write_workflow() {
    local name="$1" args="$2"
    local dir="$SERVICES_DIR/$name.workflow/Contents"
    rm -rf "$SERVICES_DIR/$name.workflow"
    mkdir -p "$dir"

    cat >"$dir/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>$name</string>
	<key>NSServices</key>
	<array>
		<dict>
			<key>NSBackgroundColorName</key>
			<string>background</string>
			<key>NSIconName</key>
			<string>NSActionTemplate</string>
			<key>NSMenuItem</key>
			<dict>
				<key>default</key>
				<string>$name</string>
			</dict>
			<key>NSMessage</key>
			<string>runWorkflowAsService</string>
			<key>NSRequiredContext</key>
			<dict>
				<key>NSApplicationIdentifier</key>
				<string>com.apple.finder</string>
			</dict>
			<key>NSSendFileTypes</key>
			<array>
				<string>public.folder</string>
			</array>
		</dict>
	</array>
</dict>
</plist>
EOF

    # The shell script gets the selected folders as arguments. It runs in
    # the background (&) so Finder's gear spinner stops at once.
    local cmd="\"\$HOME/.local/bin/claude-here\" ${args}\"\$@\" &gt;/dev/null 2&gt;&amp;1 &amp;"

    cat >"$dir/document.wflow" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AMApplicationBuild</key>
	<string>523</string>
	<key>AMApplicationVersion</key>
	<string>2.10</string>
	<key>AMDocumentVersion</key>
	<string>2</string>
	<key>actions</key>
	<array>
		<dict>
			<key>action</key>
			<dict>
				<key>AMAccepts</key>
				<dict>
					<key>Container</key>
					<string>List</string>
					<key>Optional</key>
					<true/>
					<key>Types</key>
					<array>
						<string>com.apple.cocoa.string</string>
					</array>
				</dict>
				<key>AMActionVersion</key>
				<string>2.0.3</string>
				<key>AMApplication</key>
				<array>
					<string>Automator</string>
				</array>
				<key>AMParameterProperties</key>
				<dict>
					<key>COMMAND_STRING</key>
					<dict/>
					<key>CheckedForUserDefaultShell</key>
					<dict/>
					<key>inputMethod</key>
					<dict/>
					<key>shell</key>
					<dict/>
					<key>source</key>
					<dict/>
				</dict>
				<key>AMProvides</key>
				<dict>
					<key>Container</key>
					<string>List</string>
					<key>Types</key>
					<array>
						<string>com.apple.cocoa.string</string>
					</array>
				</dict>
				<key>ActionBundlePath</key>
				<string>/System/Library/Automator/Run Shell Script.action</string>
				<key>ActionName</key>
				<string>Run Shell Script</string>
				<key>ActionParameters</key>
				<dict>
					<key>COMMAND_STRING</key>
					<string>$cmd</string>
					<key>CheckedForUserDefaultShell</key>
					<true/>
					<key>inputMethod</key>
					<integer>1</integer>
					<key>shell</key>
					<string>/bin/bash</string>
					<key>source</key>
					<string></string>
				</dict>
				<key>BundleIdentifier</key>
				<string>com.apple.RunShellScript</string>
				<key>CFBundleVersion</key>
				<string>2.0.3</string>
				<key>CanShowSelectedItemsWhenRun</key>
				<false/>
				<key>CanShowWhenRun</key>
				<true/>
				<key>Category</key>
				<array>
					<string>AMCategoryUtilities</string>
				</array>
				<key>Class Name</key>
				<string>RunShellScriptAction</string>
				<key>InputUUID</key>
				<string>$(uuidgen)</string>
				<key>Keywords</key>
				<array>
					<string>Shell</string>
					<string>Script</string>
				</array>
				<key>OutputUUID</key>
				<string>$(uuidgen)</string>
				<key>UUID</key>
				<string>$(uuidgen)</string>
				<key>UnlocalizedApplications</key>
				<array>
					<string>Automator</string>
				</array>
				<key>arguments</key>
				<dict/>
				<key>isViewVisible</key>
				<integer>1</integer>
			</dict>
		</dict>
	</array>
	<key>connectors</key>
	<dict/>
	<key>workflowMetaData</key>
	<dict>
		<key>applicationBundleID</key>
		<string>com.apple.finder</string>
		<key>applicationBundleIDsByPath</key>
		<dict>
			<key>/System/Library/CoreServices/Finder.app</key>
			<string>com.apple.finder</string>
		</dict>
		<key>applicationPath</key>
		<string>/System/Library/CoreServices/Finder.app</string>
		<key>applicationPaths</key>
		<array>
			<string>/System/Library/CoreServices/Finder.app</string>
		</array>
		<key>inputTypeIdentifier</key>
		<string>com.apple.Automator.fileSystemObject.folder</string>
		<key>outputTypeIdentifier</key>
		<string>com.apple.Automator.nothing</string>
		<key>presentationMode</key>
		<integer>15</integer>
		<key>processesInput</key>
		<false/>
		<key>serviceApplicationBundleID</key>
		<string>com.apple.finder</string>
		<key>serviceApplicationPath</key>
		<string>/System/Library/CoreServices/Finder.app</string>
		<key>serviceInputTypeIdentifier</key>
		<string>com.apple.Automator.fileSystemObject.folder</string>
		<key>serviceOutputTypeIdentifier</key>
		<string>com.apple.Automator.nothing</string>
		<key>serviceProcessesInput</key>
		<false/>
		<key>systemImageName</key>
		<string>NSActionTemplate</string>
		<key>useAutomaticInputType</key>
		<false/>
		<key>workflowTypeIdentifier</key>
		<string>com.apple.Automator.servicesMenu</string>
	</dict>
</dict>
</plist>
EOF
    plutil -lint -s "$dir/Info.plist" "$dir/document.wflow"
}

for i in "${!NAMES[@]}"; do
    write_workflow "${NAMES[$i]}" "${ARGS[$i]}"
done

# Turn both actions on in the context menu, Quick Actions and Services menu.
# Without an entry macOS decides itself, and it has hidden them after a
# restart. Skipped when SERVICES_DIR is overridden (tests).
if [[ "$SERVICES_DIR" == "$HOME/Library/Services" ]]; then
    for n in "${NAMES[@]}"; do
        defaults write pbs NSServicesStatus -dict-add \
            "\"(null) - $n - runWorkflowAsService\"" \
            '{presentation_modes = {ContextMenu = 1; FinderPreview = 1; ServicesMenu = 1; TouchBar = 0;};}'
    done
fi

# Refresh the Services menu so the new items show without logging out.
/System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true

echo "Installed in $SERVICES_DIR:"
for n in "${NAMES[@]}"; do echo "  $n"; done
echo "Right-click a folder in Finder: Quick Actions (or Services) > ..."
echo "Log: ~/Library/Logs/claude-here.log"
