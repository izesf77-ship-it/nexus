# GitHub Actions iOS

Workflow: .github/workflows/ios-unsigned-ipa.yml, runner label `xcode-27`.
Jobs: environment (проверка Xcode 27 с fail-fast), build (Rust xcframework,
xcodegen, tests, Release device build unsigned, IPA Payload, manifest, SHA256,
artifacts).

Фактический статус: не запускался — в репозитории нет runner с меткой xcode-27
(gh api runners: total_count=0), а GitHub-hosted runners не поддерживают эту метку.
