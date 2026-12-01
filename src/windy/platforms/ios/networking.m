#import <Foundation/Foundation.h>
#include <math.h>
#include <stdint.h>

extern void windyIosWebSocketOpened(intptr_t handle);
extern void windyIosWebSocketMessage(
    intptr_t handle, const void *bytes, size_t length, int binary);
extern void windyIosWebSocketEnded(intptr_t handle, const char *error);

API_AVAILABLE(ios(13.0))
@interface WindyIosWebSocket : NSObject
@property intptr_t handle;
@property BOOL opened;
@property (nonatomic, strong) NSURLSessionWebSocketTask *task;
@property (nonatomic, copy) NSArray<NSString *> *protocols;
@property (nonatomic, strong) NSTimer *deadline;
@end

@implementation WindyIosWebSocket
@end

static NSURLSession *windyWebSocketSession;
static NSMutableDictionary<NSString *, WindyIosWebSocket *> *windyWebSockets;

static NSString *windySocketKey(intptr_t handle) {
  return @(handle).stringValue;
}

API_AVAILABLE(ios(13.0))
static WindyIosWebSocket *windyRemoveSocket(NSString *key) {
  WindyIosWebSocket *socket = windyWebSockets[key];
  [windyWebSockets removeObjectForKey:key];
  [socket.deadline invalidate];
  return socket;
}

API_AVAILABLE(ios(13.0))
static void windyEndSocket(NSString *key, NSString *error) {
  WindyIosWebSocket *socket = windyRemoveSocket(key);
  if (!socket) return;
  if (error) [socket.task cancel];
  windyIosWebSocketEnded(socket.handle, error.UTF8String);
}

API_AVAILABLE(ios(13.0))
static void windyReceiveMessage(NSString *key) {
  [windyWebSockets[key].task receiveMessageWithCompletionHandler:
    ^(NSURLSessionWebSocketMessage *message, NSError *error) {
      dispatch_async(dispatch_get_main_queue(), ^{
        WindyIosWebSocket *socket = windyWebSockets[key];
        if (!socket) return;
        if (error) {
          BOOL receivedClose =
            socket.task.closeCode != NSURLSessionWebSocketCloseCodeInvalid;
          windyEndSocket(key, receivedClose ? nil : error.localizedDescription);
          return;
        }
        BOOL binary = message.type == NSURLSessionWebSocketMessageTypeData;
        NSData *data = binary ? message.data :
          [message.string dataUsingEncoding:NSUTF8StringEncoding];
        windyIosWebSocketMessage(socket.handle, data.bytes, data.length, binary);
        windyReceiveMessage(key);
      });
    }];
}

API_AVAILABLE(ios(13.0))
@interface WindyIosWebSocketDelegate : NSObject <NSURLSessionWebSocketDelegate>
@end

@implementation WindyIosWebSocketDelegate
- (void)URLSession:(NSURLSession *)session
     webSocketTask:(NSURLSessionWebSocketTask *)task
didOpenWithProtocol:(NSString *)protocol {
  NSString *key = task.taskDescription;
  WindyIosWebSocket *socket = windyWebSockets[key];
  if (!socket) return;
  if (socket.protocols.count &&
      (!protocol || ![socket.protocols containsObject:protocol])) {
    windyEndSocket(key, @"Server did not select an offered WebSocket subprotocol");
    return;
  }
  [socket.deadline invalidate];
  socket.deadline = nil;
  socket.opened = YES;
  windyIosWebSocketOpened(socket.handle);
  windyReceiveMessage(key);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
  NSString *key = task.taskDescription;
  WindyIosWebSocket *socket = windyWebSockets[key];
  // Once open, receive completion delivers messages before reporting closure.
  if (socket && !socket.opened) {
    windyEndSocket(key, error.localizedDescription ?: @"WebSocket handshake failed");
  }
}
@end

const char *windyIosWebSocketStart(
    intptr_t handle, const char *address, const char *protocols, double deadline) {
  if (@available(iOS 13.0, *)) {
    NSString *urlString = [NSString stringWithUTF8String:address];
    NSURL *url = urlString ? [NSURL URLWithString:urlString] : nil;
    NSString *scheme = url.scheme.lowercaseString;
    if (!url.host.length ||
        !([scheme isEqualToString:@"ws"] || [scheme isEqualToString:@"wss"])) {
      return "Invalid WebSocket URL";
    }
    NSArray<NSString *> *offer = *protocols ?
      [[NSString stringWithUTF8String:protocols] componentsSeparatedByString:@","] : @[];
    if (!windyWebSocketSession) {
      windyWebSockets = [NSMutableDictionary dictionary];
      windyWebSocketSession = [NSURLSession
        sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration
                         delegate:[WindyIosWebSocketDelegate new]
                    delegateQueue:NSOperationQueue.mainQueue];
    }
    NSString *key = windySocketKey(handle);
    WindyIosWebSocket *socket = [WindyIosWebSocket new];
    socket.handle = handle;
    socket.protocols = offer;
    socket.task = offer.count ?
      [windyWebSocketSession webSocketTaskWithURL:url protocols:offer] :
      [windyWebSocketSession webSocketTaskWithURL:url];
    socket.task.taskDescription = key;
    windyWebSockets[key] = socket;
    if (deadline > 0 && isfinite(deadline)) {
      socket.deadline = [[NSTimer alloc]
        initWithFireDate:[NSDate dateWithTimeIntervalSince1970:deadline]
                interval:0 repeats:NO block:^(NSTimer *timer) {
        if (windyWebSockets[key].deadline == timer) {
          windyEndSocket(key, @"WebSocket connection deadline exceeded");
        }
      }];
      [[NSRunLoop mainRunLoop] addTimer:socket.deadline forMode:NSRunLoopCommonModes];
    }
    [socket.task resume];
    return NULL;
  }
  return "WebSockets require iOS 13 or later";
}

void windyIosWebSocketDeferError(intptr_t handle, const char *message) {
  NSString *error = [NSString stringWithUTF8String:message];
  dispatch_async(dispatch_get_main_queue(), ^{
    windyIosWebSocketEnded(handle, error.UTF8String);
  });
}

void windyIosWebSocketSend(
    intptr_t handle, const void *bytes, size_t length, int binary) {
  if (@available(iOS 13.0, *)) {
    NSString *key = windySocketKey(handle);
    WindyIosWebSocket *socket = windyWebSockets[key];
    if (!socket) return;
    NSURLSessionWebSocketMessage *message;
    if (binary) {
      NSData *data = [NSData dataWithBytes:bytes length:length];
      message = [[NSURLSessionWebSocketMessage alloc] initWithData:data];
    } else {
      NSString *text = [[NSString alloc]
        initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
      if (!text) return;
      message = [[NSURLSessionWebSocketMessage alloc] initWithString:text];
    }
    [socket.task sendMessage:message completionHandler:^(NSError *error) {
      if (error) {
        dispatch_async(dispatch_get_main_queue(), ^{
          WindyIosWebSocket *activeSocket = windyWebSockets[key];
          if (activeSocket &&
              activeSocket.task.closeCode == NSURLSessionWebSocketCloseCodeInvalid) {
            windyEndSocket(key, error.localizedDescription);
          }
        });
      }
    }];
  }
}

void windyIosWebSocketClose(intptr_t handle) {
  if (@available(iOS 13.0, *)) {
    WindyIosWebSocket *socket = windyRemoveSocket(windySocketKey(handle));
    if (socket.opened) {
      [socket.task cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure
                               reason:nil];
    } else {
      [socket.task cancel];
    }
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    windyIosWebSocketEnded(handle, NULL);
  });
}
