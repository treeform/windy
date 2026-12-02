import ../apple/foundation, uidefs
export foundation, uidefs

type
  NSURL* = distinct int
  NSURLSession* = distinct int
  NSURLSessionConfiguration* = distinct int
  NSURLSessionWebSocketTask* = distinct int
  NSURLSessionWebSocketMessage* = distinct int
  NSOperationQueue* = distinct int
  NSDate* = distinct int

const
  NSURLSessionWebSocketMessageTypeData* = 0
  NSURLSessionWebSocketCloseCodeInvalid* = 0
  NSURLSessionWebSocketCloseCodeNormalClosure* = 1000

objc:
  proc URLWithString*(class: typedesc[NSURL], x: NSString): NSURL
    ## Creates a URL from its string representation.
  proc host*(self: NSURL): NSString
    ## Returns the host name of the URL.
  proc scheme*(self: NSURL): NSString
    ## Returns the protocol scheme of the URL.
  proc ephemeralSessionConfiguration*(
    class: typedesc[NSURLSessionConfiguration]
  ): NSURLSessionConfiguration
    ## Creates a session configuration that keeps credentials in memory.
  proc mainQueue*(class: typedesc[NSOperationQueue]): NSOperationQueue
    ## Returns the serial operation queue for the main thread.
  proc sessionWithConfiguration*(
    class: typedesc[NSURLSession],
    x: NSURLSessionConfiguration,
    delegate: ID,
    delegateQueue: NSOperationQueue
  ): NSURLSession
    ## Creates a session delivering delegate events on the supplied queue.
  proc webSocketTaskWithURL*(
    self: NSURLSession, x: NSURL
  ): NSURLSessionWebSocketTask
    ## Creates an unstarted WebSocket task.
  proc webSocketTaskWithURL*(
    self: NSURLSession, x: NSURL, protocols: NSArray
  ): NSURLSessionWebSocketTask
    ## Creates an unstarted WebSocket task with ordered subprotocols.
  proc resume*(self: NSURLSessionWebSocketTask)
    ## Starts the WebSocket handshake.
  proc cancel*(self: NSURLSessionWebSocketTask)
    ## Cancels the task without a closing frame.
  proc cancelWithCloseCode*(
    self: NSURLSessionWebSocketTask, x: int, reason: NSData
  )
    ## Closes an opened WebSocket with a close code.
  proc closeCode*(self: NSURLSessionWebSocketTask): int
    ## Returns the last close code or zero if the connection remains open.
  proc receiveMessageWithCompletionHandler*(
    self: NSURLSessionWebSocketTask, x: pointer
  )
    ## Receives a complete WebSocket message using a native completion block.
  proc sendMessage*(
    self: NSURLSessionWebSocketTask,
    x: NSURLSessionWebSocketMessage,
    completionHandler: pointer
  )
    ## Sends a complete WebSocket message using a native completion block.
  proc initWithData*(
    self: NSURLSessionWebSocketMessage, x: NSData
  ): NSURLSessionWebSocketMessage
    ## Creates a binary WebSocket message.
  proc initWithString*(
    self: NSURLSessionWebSocketMessage, x: NSString
  ): NSURLSessionWebSocketMessage
    ## Creates a UTF-8 WebSocket message.
  proc `type`*(self: NSURLSessionWebSocketMessage): int
    ## Returns the native WebSocket message kind.
  proc string*(self: NSURLSessionWebSocketMessage): NSString
    ## Borrows the contents of a WebSocket text message.
  proc data*(self: NSURLSessionWebSocketMessage): NSData
    ## Borrows the contents of a WebSocket binary message.
  proc integerValue*(self: NSNumber): int
    ## Unboxes a native integer.
  proc dateWithTimeIntervalSince1970*(
    class: typedesc[NSDate], x: float64
  ): NSDate
    ## Creates the native date for a Unix timestamp.
  proc initWithFireDate*(
    self: NSTimer,
    x: NSDate,
    interval: float64,
    target: ID,
    selector: SEL,
    userInfo: ID,
    repeats: bool
  ): NSTimer
    ## Creates a timer calling a selector on its target.
  proc userInfo*(self: NSTimer): ID
    ## Borrows the object stored on the timer.
