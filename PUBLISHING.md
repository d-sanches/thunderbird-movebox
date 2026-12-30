# Publishing to GitHub

This folder is a prepared repository, **not yet an online GitHub repository**.

## Before publishing

1. Review the code and the documentation for sensitive identifiers or personal data.
2. Decide whether to add an open-source license. No license is included, so standard copyright restrictions apply.
3. Decide on the repository owner/organization and whether it should be public.

## Publish with GitHub CLI

Install and authenticate the [GitHub CLI](https://cli.github.com/) on your computer, then run **inside this folder**:

```bash
git init -b main
git add .
git commit -m "Initial release v1.9.1"
gh auth login
gh repo create thunderbird-movebox --public --source=. --remote=origin --push
```

If you already created `d-sanches/thunderbird-movebox` in the GitHub website (empty repository), use this instead of `gh repo create`:

```bash
git init -b main
git add .
git commit -m "Initial release v1.9.1"
git remote add origin https://github.com/d-sanches/thunderbird-movebox.git
git push -u origin main
```

Do **not** run both sequences. Avoid initializing the online repository with an extra README or license if you're pushing the existing one.

## Build release download files

```bash
python3 tools/validate.py
python3 tools/build_release.py
```

This writes two ZIP files into `dist/`. In your GitHub repository, create a release tagged `v1.9.1` and attach those two files. GitHub Releases can host distributable archives separately from the source tree.

**Note:** This release's Windows v1.9.1 modifications have not been verified on a real Windows 11 machine, so describe it accurately in the Release notes.
