SWIFT_TEST = swift test
RUN_TEST = scratch="$$(python3 scripts/apple-storage.py swift)" && $(SWIFT_TEST) --scratch-path "$${SCRATCH_PATH:-$$scratch}"

.PHONY: check check-fast check-docs check-colors test test-fast test-triage

check: test check-docs check-colors

check-fast: test-fast check-docs check-colors

test:
	$(RUN_TEST) $(if $(and $(filter test,$(MAKECMDGOALS)),$(FILTER)),--filter "$$FILTER")

test-fast:
	$(RUN_TEST) --filter "LaneTests|TriageLearningTests|MarketingDigestAndLaneSyncTests|RoutingRulesTests|DailyDriverComposeTests|BodyBackfillTests|ServerSettingsTests|InboxActionsTests|UndoTests|FormatTests|HTMLReaderTests|QuotedHistoryTests|AttachmentTests|RichEditorTests|ThemeContrastTests"

test-triage:
	$(RUN_TEST) --filter "LaneTests|TriageLearningTests|MarketingDigestAndLaneSyncTests|RoutingRulesTests|DailyDriverComposeTests|TriageKeysTests"

check-docs:
	node scripts/check-doc-links.mjs

check-colors:
	node scripts/check-colors.mjs

.PHONY: cleanup-storage
cleanup-storage:
	python3 scripts/apple-storage.py clean
