// Command blitzkvm-mobile is the engine as a C library for the iPhone app
// (go build -buildmode=c-archive): iOS apps can't launch a helper process, so
// the engine runs inside the app and speaks pkg/engineipc over a socket pair,
// exactly as the Mac's helper does over stdin and stdout. The exported
// functions are declared in ios/Engine/BlitzKVMEngine.h.
package main

import "C"

import (
	"context"
	"os"
	"runtime/debug"
	"sync"

	"github.com/wottpal/blitzkvm/pkg/engine"
	"github.com/wottpal/blitzkvm/pkg/logging"
)

// memoryLimit keeps the garbage collector ahead of iOS, which ends apps that
// use too much; a session needs 20-35 MB.
const memoryLimit = 120 << 20

var setUp sync.Once

// BKEngineRun runs one session's engine on fd (one end of a socket pair) and
// returns once the other end is closed. It takes fd over. Each session has
// its own call, on a thread of its own.
//
//export BKEngineRun
func BKEngineRun(fd C.int) C.int {
	setUp.Do(func() { debug.SetMemoryLimit(memoryLimit) })
	conn := os.NewFile(uintptr(fd), "engine")
	if conn == nil {
		return 1
	}
	defer func() { _ = conn.Close() }()
	if err := engine.Run(context.Background(), conn, conn); err != nil {
		log := logging.Subsystem("engine")
		log.Error().Err(err).Msg("the engine ended")
		return 1
	}
	return 0
}

// BKEngineSetLog sends the engine's log (JSON lines) to fd, which it takes
// over. Call it once, before the first session.
//
//export BKEngineSetLog
func BKEngineSetLog(fd C.int) {
	if out := os.NewFile(uintptr(fd), "log"); out != nil {
		_ = logging.Configure("")
		logging.SetOutput(out, false)
	}
}

func main() {}
