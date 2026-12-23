# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [v2.1.1] - 2026-12-23

### Fixed
- **Single-branch clones**: Update checks and updates now work in repos cloned with `--single-branch`, including clones of a tag. Previously `origin/main` was never created, so checks reported no updates and updates failed
- **Failed checks reported as up to date**: If the current branch can't be compared with `origin/main` (including when there is no `origin` remote), the check now reports an error instead of "up to date"

## [v2.1.0] - 2026-12-09

### Fixed
- **Version switch safety check**: Uncommitted changes are now detected reliably before switching versions. Previously, the first changed file could be missed, which let a checkout run over local edits
- **False update notifications in versioned releases mode**: `:UpdaterCheck`, the startup check, and periodic checks now report updates only when a newer release exists, not when `origin/main` has unreleased commits
- **Stash handling on non-main branches**: Updates no longer pop an unrelated older stash when only untracked files are present, and local changes are restored after a failed merge
- **Local changes lost on failed update**: A failed pull or merge no longer discards uncommitted changes during rollback. Success is now judged by git's exit status instead of matching words like `error:` in the output
- **Release order tiebreak**: Tags created in the same second are now ordered by version instead of falling back to ascending name order
- **UI freeze**: Checking GitHub auth (`gh auth status`) no longer blocks the editor during refresh and rendering
- **Current tag highlight**: The current tag in the TUI header is now highlighted (it never matched tags containing dots)
- **`|` in commit subjects and release notes**: Commit subjects and tag messages containing `|` (e.g. markdown tables) are now parsed correctly
- **Missing GitHub release data**: Up to 100 releases are fetched from the GitHub API instead of the default 30
- **Prerelease ordering**: Numeric prerelease parts compare numerically (`rc10` > `rc9`)
- **Branch membership check**: Now exact; `main` no longer matches `main-old`
- **Wrong Neovim binary**: Plugin restore jobs now use the running Neovim (`v:progpath`) instead of the first `nvim` on `PATH`
- **Releases missing when offline**: If fetching fails, the TUI now shows releases from local tags instead of none
- **Slower refresh**: Opening or refreshing the TUI makes one network fetch instead of two

### Changed
- Updating `main` with uncommitted changes while `git.autostash = false` now refuses with a message instead of risking those changes
- Replaced deprecated Neovim APIs (`nvim_buf_set_option`, `nvim_win_set_option`, `nvim_buf_add_highlight`)

### Deprecated
- `timeout_utility` is ignored (timeouts are enforced by `vim.system`). The `timeout` command health check was removed

### Internal
- CI lints with selene through `cosmicbuffalo/selene-action` (the previous action was removed from GitHub)

## [v2.0.0] - 2026-02-09

### Added
- **Vim helpdoc**: Run `:help updater` to see the vim helpdoc

### Fixed
- **Release Order**: Release versions are now sorted by commit timestamp of release tag, not semantic version string

## [v2.0.0-pre] - 2026-02-06

### Added
- **Versioned Releases Mode** (`versioned_releases_only = true`): New release-based version management
  - Pin dotfiles to specific semantic version tags (e.g., `v1.0.0`)
  - Automatic plugin restoration via `lazy.restore()` when switching versions
  - Automatic mason tool restoration via `mason-lock.restore()` (if mason-lock.nvim is installed)
  - Version switching runs plugin/tool restoration in a headless Neovim instance to avoid UI conflicts
- **`:DotfilesVersion` Command**: Interactive version management
  - No arguments: opens version picker with release titles and prerelease indicators
  - With tag argument: switches to specific version (e.g., `:DotfilesVersion v1.2.0`)
  - `latest` argument: switches to the newest release tag
  - Tab completion for available version tags
- **Release-Focused TUI**: New interface for versioned releases mode
  - Browse all release tags with expand/collapse for details
  - Cursor constraining to navigate only between release/commit lines
  - `s` keybind to switch to release under cursor
  - `U` keybind to switch to latest release
  - `Enter` to expand/collapse release details
  - `y` keybind to copy release URL to clipboard
- **GitHub Release Integration**: Fetch release metadata from GitHub API
  - Show release notes when expanding releases
  - Supports `gh` CLI (private repos) with `curl` fallback (public repos only)
- **New Test Coverage**: 75+ new tests for versioned releases features

### Changed
- **README Rewritten**: Focus on versioned releases as the primary use case
  - Quick start guide for creating releases
  - Comprehensive documentation of `:DotfilesVersion` command
  - Updated configuration examples
  - Migration guide from legacy mode
- **Neovim Version Requirement**: Increased to 0.10.0+ (for `vim.system()` support)
- **Config Validation**: Removed `repo_path` validation - errors surface on first use instead
- **Health Check**: Removed `repo_path` health check, added GitHub API method detection

### Deprecated
- **Legacy Mode** (`versioned_releases_only = false`): Deprecated, will be removed in a future release
  - Commit-based updates without version pinning
  - Direct pull from main branch
  - Users should migrate to versioned releases mode
- **Periodic checks**: Deprecated, will be removed in a future release
- **Lualine integration support**: Deprecated, will be removed in a future release
  - With the switch to semantic versioning, a new integration will be built eventually

## [v1.0.0] - 2026-01-20

Major refactor to async architecture with smart plugin update detection and comprehensive test coverage.

### Added
- **Async Architecture**: All git and plugin operations now use non-blocking async patterns via `vim.system()`
  - Git operations (fetch, pull, merge, status) are fully async with callbacks
  - Plugin update checking runs in parallel for better performance
- **Smart Plugin Direction Detection**: Compares git commit timestamps to determine if installed plugins are newer or older than lockfile
- **Multi-line Status Messages**: Status area now supports multiple lines with independent highlighting
  - Green message for actual updates available
  - Yellow message for plugins that can be downgraded
- **Test Suite**: Comprehensive test coverage using plenary.nvim
  - 134 unit tests across all modules
  - Test helpers for git repo setup, async waiting, and notification capture
  - CI workflow for automated testing via GitHub Actions
- **Linting**: Added selene linter configuration and Makefile targets

### Changed
- **`Git.update_repo()` API simplified**: No longer requires `current_branch` argument - fetches branch internally
- **`get_current_branch()` made private**: Now a local function in `git.lua` since it's only used internally
- **`get_plugin_updates()` made async**: Returns `{ all_updates, plugins_behind, plugins_ahead }` via callback
- **Operations module refactored**: Extracted refresh steps into named functions for better readability
- **Health check moved to `:checkhealth`**: Streamlined validation logic and removed redundant checks
