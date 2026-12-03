import std/asyncdispatch
import windy/http

let dispatcher = getGlobalDispatcher()
var called {.threadvar.}: bool
callSoon(proc() = called = true)

doAssert httpWaitTimeout(50) == 50
pollHttp()
doAssert getGlobalDispatcher() == dispatcher
doAssert not called

poll(0)
doAssert called
