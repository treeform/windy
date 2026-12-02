import ../apple/objc

# Some SDK protocols only become visible to the runtime when an application
# references them. Let Clang emit the SDK's complete protocol descriptions.
{.localPassC: "-x objective-c".}
{.emit: """
#import <Foundation/Foundation.h>
#import <MetalKit/MetalKit.h>
#import <UIKit/UIKit.h>
""".}

proc iosProtocol*(name: string): Protocol {.raises: [].} =
  ## Returns protocol metadata for Windy's UIKit and Foundation delegates.
  case name
  of "UIApplicationDelegate":
    {.emit: "`result` = (NI)@protocol(UIApplicationDelegate);".}
  of "UIWindowSceneDelegate":
    {.emit: "`result` = (NI)@protocol(UIWindowSceneDelegate);".}
  of "MTKViewDelegate":
    {.emit: "`result` = (NI)@protocol(MTKViewDelegate);".}
  of "UIKeyInput":
    {.emit: "`result` = (NI)@protocol(UIKeyInput);".}
  of "UITextViewDelegate":
    {.emit: "`result` = (NI)@protocol(UITextViewDelegate);".}
  of "UIEditMenuInteractionDelegate":
    {.emit: "`result` = (NI)@protocol(UIEditMenuInteractionDelegate);".}
  of "NSURLSessionWebSocketDelegate":
    {.emit: "`result` = (NI)@protocol(NSURLSessionWebSocketDelegate);".}
  else:
    result = objc_getProtocol(name.cstring)
