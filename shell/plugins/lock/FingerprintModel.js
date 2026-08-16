// Retry pacing for the lock screen's fingerprint loop. A finger that merely
// failed to match invites another attempt right away, but a device error means
// fprintd cannot use the sensor at all — most commonly a claim wedged by a
// verify that raced system suspend. fprintd's only self-recovery is exiting
// after 30 seconds without clients, and retrying every 250ms keeps that timer
// from ever expiring, so consecutive device errors back off exponentially to a
// ceiling above fprintd's idle exit.

var MATCH_RETRY_MS = 250
var ERROR_RETRY_BASE_MS = 1000
var ERROR_RETRY_CAP_MS = 40000

function retryDelayMs(errorStreak) {
  if (errorStreak <= 0) return MATCH_RETRY_MS
  var delay = ERROR_RETRY_BASE_MS * Math.pow(2, errorStreak - 1)
  return Math.min(delay, ERROR_RETRY_CAP_MS)
}

if (typeof module !== "undefined") {
  module.exports = {
    MATCH_RETRY_MS: MATCH_RETRY_MS,
    ERROR_RETRY_BASE_MS: ERROR_RETRY_BASE_MS,
    ERROR_RETRY_CAP_MS: ERROR_RETRY_CAP_MS,
    retryDelayMs: retryDelayMs
  }
}
