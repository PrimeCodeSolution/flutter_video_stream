# Releases

Merge a PR into `main` that changes the root `pubspec.yaml` version and adds a matching `## <version>` section to `CHANGELOG.md`. GitHub runs analysis, the package tests, the Chrome promotion test, and a publish dry run. It then tags the tested commit, publishes to pub.dev, and copies that version’s changelog into a GitHub Release.

## One-time setup

1. In the [package admin settings](https://pub.dev/packages/flutter_video_stream/admin), enable publishing from GitHub Actions. Set the repository to `PrimeCodeSolution/flutter_video_stream` and the tag pattern to `v{{version}}`. Leave the optional publishing environment empty.
2. Install a GitHub App on this repository with **Contents: Read and write**. In the repository’s [environment settings](https://github.com/PrimeCodeSolution/flutter_video_stream/settings/environments), create `release-tag`, allow deployments from the `main` branch, and add the App’s client ID as the variable `RELEASE_APP_CLIENT_ID` and its PEM private key as the secret `RELEASE_APP_PRIVATE_KEY`. Leave required reviewers off for unattended releases. The App pushes the tag. The publish job uses GitHub OIDC.

GitHub suppresses tag-push workflows created with the default workflow token. Protect the `v*` tags with a tag ruleset if you need to restrict who can publish. [GitHub token behavior](https://docs.github.com/en/actions/concepts/security/github_token) · [pub.dev publishing requirements](https://dart.dev/tools/pub/automated-publishing)

## First run and recovery

Merging this workflow also checks the version already on `main`. It tags and publishes 0.2.0 if that version is still missing from pub.dev. If the manual upload has already finished, it skips that version.

If setup fails before the tag exists, rerun the failed job or run **Release** from `main` in the Actions tab. If the tag already exists, choose **Re-run all jobs** on the original **tag-push** run so it checks pub.dev again. Existing tags stay in place. An already published version skips the upload and can finish the GitHub Release step.
