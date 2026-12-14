SWIFT_TEST = swift test $(if $(SCRATCH_PATH),--scratch-path "$(SCRATCH_PATH)")

.PHONY: check check-fast check-docs check-colors test test-fast test-triage

check: test check-docs check-colors

check-fast: test-fast check-docs check-colors

test:
	$(SWIFT_TEST)

test-fast:
	$(SWIFT_TEST) --filter "LaneTests|TriageLearningTests|MarketingDigestAndLaneSyncTests|RoutingRulesTests|DailyDriverComposeTests|BodyBackfillTests|ServerSettingsTests|InboxActionsTests|UndoTests|FormatTests|HTMLReaderTests|QuotedHistoryTests|AttachmentTests|RichEditorTests|ThemeContrastTests"

test-triage:
	$(SWIFT_TEST) --filter "LaneTests|TriageLearningTests|MarketingDigestAndLaneSyncTests|RoutingRulesTests|DailyDriverComposeTests|TriageKeysTests"

check-docs:
	node scripts/check-doc-links.mjs

check-colors:
	node scripts/check-colors.mjs
