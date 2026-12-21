-- =====================================================================
-- Clear ALL taps and shifts (test data or a rehearsal) before the real event.
-- Keeps the posts and the PIN. Cannot be undone: export a CSV first if needed.
-- =====================================================================

truncate pitp.events, pitp.shifts;
