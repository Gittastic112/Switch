# Switch tests

Run the commands below from the `Switch` directory. The build runs the offline suites for window identity, cycling, shortcut consent, Apple Events, titles and preview matching. To check the installed binary without rebuilding or opening a live session, run `python3 -B Tests/verify_release.py`.

## Disposable full-screen preview check

This check uses the normal Switch app and its configured shortcut. Enable **Show Window Previews** and **Find Chrome Windows Across Spaces**. The fixture requires Google Chrome in `/Applications` and creates two colored Chrome windows in a temporary profile.

```sh
run_dir="$(python3 -B -c 'import pathlib, tempfile, uuid; p = pathlib.Path(tempfile.gettempdir()).resolve() / ("SwitchTrial-" + str(uuid.uuid4())); p.mkdir(mode=0o700); print(p)')"
python3 -B Tests/ChromeLive/fixture.py "$run_dir" --fullscreen-pair &
fixture_pid=$!
```

When ready for the fixture to take focus, run `touch "$run_dir/prepare-fullscreen"`. Wait for `fullscreen-state.json` in that directory to report `ready: true`. The fixture checks both native full-screen states and WindowServer’s visible window numbers, then leaves red in front. Hold the configured modifier, tap Tab once and look at the thumbnail before releasing. It should be blue. Repeat from blue and the thumbnail should be red. The helper targets its own Chrome process through an inherited pipe.

These commands close the disposable browser and remove its profile and local test pages.

```sh
touch "$run_dir/stop-chrome-fixture"
wait "$fixture_pid"
```

The private run directory retains the fixture observations for review.

## Automated live trials

Build the separate helper with `./build.sh --live-tests`. For native fixtures also run `bash Tests/Live/build.sh`. Switch Live Tests needs its own Accessibility grant and uses Option + Tab. Quit the everyday Switch app first if it already owns Option + Tab. Reopen it after the trial.

Create a fresh private `run_dir` as above. For Chrome cases, start the fixture with the option in the table in place of `--fullscreen-pair`. For native cases, launch each required app from `build/live/live-fixtures/` with `--args --live-dir "$run_dir"` through `open`. Launch the helper through Launch Services with the chosen flag and just the directory name. For the two-window Chrome trial, run the following command.

```sh
open -n -g build/live/Switch.app --args --chrome-windows-live-test "${run_dir##*/}"
```

| Trial flag | Fixtures and setup | Saved run |
| --- | --- | --- |
| `--live-test` | After `trial.json` reports `waiting_fixtures`, open SwitchFixtureA.app and SwitchFixtureB.app. | [Three native windows](Results/option-tab-live-verification.json) |
| `--chrome-window-live-test` | Default fixture. One Chrome window contains six tabs. | [Single window](Results/chrome-single-window-live-verification.json) |
| `--chrome-windows-live-test` | `--two-windows` | [Two Chrome windows](Results/chrome-windows-live-verification.json) |
| `--chrome-fullscreen-live-test` | `--two-windows`. The helper puts the windows in native full screen. | [Separate Spaces](Results/chrome-fullscreen-live-verification.json) |
| `--chrome-cold-live-test` | Keep both disposable windows full-screen from the preceding trial. Quit and reopen the helper for this flag with the same run directory. Allow its Chrome Automation request. | [Cold discovery](Results/chrome-cold-live-verification.json) |
| `--chrome-three-windows-live-test` | `--three-windows` | [Overlapping windows](Results/chrome-three-windows-live-verification.json) |
| `--chrome-address-three-windows-live-test` | `--three-windows`. The helper focuses the address bar. | [Address-bar regression](Results/chrome-address-three-windows-live-verification.json) |
| `--chrome-peer-live-test` | `--two-windows`. Bring SwitchFixtureB.app forward once both Chrome windows are ready. | [Cross-app selection](Results/chrome-peer-live-verification.json) |

Read the outcome and any manual input instructions in `trial.json`. Quit the helper afterward. Create `stop-chrome-fixture` in the run directory to close the Chrome fixture or `stop-fixtures` for the native apps. Revoke temporary grants for **Switch Live Tests** under **Privacy & Security** after testing.

The linked JSON files preserve earlier observations and identify the tested binary by its code-directory hash. The cold-start record came from an integration build before the live driver was separated. The current app’s signature and offline checks can be verified independently.
