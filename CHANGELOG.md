# Changelog

All notable changes to Utter are documented here, following [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.2.0] - Unreleased

### Added

- Unified sidebar window for setup, Home, History, Dictionary, Settings, and About.
- Home readiness checks, dictation trial, and history-based usage estimates.

### Changed

- The main window opens on every launch, including at login. The Dock icon appears while it is open; closing it keeps Utter running in the menu bar.

## [0.1.0] - Unreleased

### Added

- Native Apple Silicon menu-bar dictation for macOS 26+, with a recording overlay and permission checklist.
- Hold-to-talk, double-tap locking, Escape cancellation, selectable modifier hotkeys, and a 10-minute recording limit.
- Live on-device Apple speech, language asset downloads, and automatic OpenRouter fallback.
- Optional OpenRouter cloud transcription with live chunks, ordered joining, and whole-recording retry.
- Optional AI cleanup through OpenRouter or Apple Intelligence, with filler removal, grammar/self-correction editing, per-app tones and overrides, and deadline/error fallback.
- Personal dictionary with preferred vocabulary and deterministic phrase replacements.
- Searchable local text history, raw/final comparison, copy/delete controls, retention settings, cleanup status, and STT/cleanup/total timings.
- Insertion into the original app with clipboard restoration and manual last-transcript copy.
- Locally stored OpenRouter key, configurable models/language, and launch at login.
- End-user installation, update and privacy documentation, contributor architecture/setup guides, MIT license, community policies, and issue/PR templates.
