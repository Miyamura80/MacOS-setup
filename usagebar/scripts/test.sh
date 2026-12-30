#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/checks
clang -Wall -Wextra -Werror -I Sources/KeychainInteraction/include \
  -c Sources/KeychainInteraction/KeychainInteraction.c -o .build/checks/KeychainInteraction.o
swiftc -swift-version 5 -warnings-as-errors -I Sources/KeychainInteraction/include \
  Sources/UsageBar/Usage.swift Sources/UsageBar/UsageTime.swift Sources/UsageBar/CodexProvider.swift \
  Sources/UsageBar/CommandOutput.swift Sources/UsageBar/AntigravityProvider.swift \
  Sources/UsageBar/ClaudeProvider.swift Sources/UsageBar/AppModel.swift Sources/UsageBar/ClaudeSignIn.swift \
  Sources/UsageBar/UsageHistory.swift \
  Sources/UsageBar/ClaudeCredentialRenewal.swift \
  Sources/UsageBar/ClaudeKeychainReader.swift \
  Sources/UsageBar/ApplicationMenu.swift \
  Tests/UsageBarTests/UsageTests.swift Tests/UsageBarTests/ProviderTests.swift \
  Tests/UsageBarTests/ModelTests.swift Tests/UsageBarTests/PublicationTests.swift Tests/UsageBarTests/TimeTests.swift \
  Tests/UsageBarTests/SignInTests.swift \
  Tests/UsageBarTests/HistoryTests.swift \
  Tests/UsageBarTests/RenewalTests.swift \
  Tests/UsageBarTests/EditingTests.swift \
  Tests/UsageBarTests/KeychainReaderTests.swift \
  scripts/BundlePublication.swift .build/checks/KeychainInteraction.o -o .build/checks/UsageChecks
.build/checks/UsageChecks
