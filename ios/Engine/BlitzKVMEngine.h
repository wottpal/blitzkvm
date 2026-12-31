// The Go engine (cmd/blitzkvm-mobile), linked into the app as a static
// library that ios/scripts/build-engine.sh builds.
#ifndef BLITZKVM_ENGINE_H
#define BLITZKVM_ENGINE_H

/// Runs one session's engine on `fd`, one end of a socket pair, until the
/// other end is closed. Blocks: call it on a thread of its own.
int BKEngineRun(int fd);

/// Sends the engine's log to `fd`. Once, before the first session.
void BKEngineSetLog(int fd);

#endif
