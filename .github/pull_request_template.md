## Summary

Describe the problem and resulting behavior. Link the relevant issue, if any.

## Verification

- Build: `xcodegen && xcodebuild -scheme Utter -destination 'platform=macOS,arch=arm64' build`
- Tests: `xcodebuild -scheme Utter -destination 'platform=macOS,arch=arm64' test`
- Other checks performed:

Report actual results, including anything not run and why.

## Human checks and risks

State what still needs a person, real microphone, permissions, or paid provider calls. Mention changes to data handling or distribution when applicable.

## Checklist

- [ ] Changes are focused and follow existing style/module boundaries.
- [ ] Relevant tests and docs/changelog are updated.
- [ ] No keys, personal data, local signing settings, generated projects, or build output are included.
