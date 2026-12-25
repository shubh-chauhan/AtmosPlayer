# Working on Atmos Player

How the owner wants changes delivered:

1. **The app update comes first.** Commit a requested change, push it to `main` straight away and let
   "Build unsigned IPA" publish it to SideStore. Don't hold it back for tests or screenshots.
2. **Tests run in the background.** "Checks" starts by itself once the build has finished. Nothing
   that isn't needed for the .ipa belongs in `build.yml`. GitHub often has only one free Mac, so
   don't start another Mac job while a build is waiting or running.
3. **Fix what they find without being asked.** If the build or Checks fails because of a bug, fix it,
   push again, and say what was wrong. Never skip or weaken a test to make it pass.

There is no separate beta app, by choice. There is no Mac either: compiling and the simulator only
happen in GitHub Actions. HDR, Dolby Vision, Atmos, gestures and haptics can only be judged on the
owner's iPhone, so say when a change needs that.
