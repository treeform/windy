import ../apple/[blocks, foundation], protocols, uidefs

const
  ActionMask = 15.cuint
  PasteAction = 2
  ActionTitles = ["Copy", "Cut", "Paste", "Select All"]

type
  UIEditMenuInteraction = distinct int
  UIEditMenuConfiguration = distinct int
  UIMenu = distinct int
  UIAction = distinct int
  UICommand = distinct int

  MenuAction = proc(action: cint) {.cdecl.}

  EditMenu = object
    interaction: UIEditMenuInteraction
    host: ID
    bounds: CGRect
    actions: cuint
    hasPasteResponder: bool
    generation: uint
    callback: MenuAction

  ActionCapture = tuple[action: cint, generation: uint]

var
  editMenu: EditMenu
  editMenuDelegate: ID
  pasteGenerationKey: byte

objc:
  proc initWithDelegate(
    self: UIEditMenuInteraction, x: ID
  ): UIEditMenuInteraction
    ## Creates the interaction with an externally retained delegate.
  proc dismissMenu(self: UIEditMenuInteraction)
    ## Starts dismissal of the active menu.
  proc presentEditMenuWithConfiguration(
    self: UIEditMenuInteraction, x: UIEditMenuConfiguration
  )
    ## Presents the menu at the configured anchor.
  proc addInteraction(self: UIView, x: UIEditMenuInteraction)
    ## Attaches the interaction to the host.
  proc removeInteraction(self: UIView, x: UIEditMenuInteraction)
    ## Detaches the interaction from the host.
  proc configurationWithIdentifier(
    class: typedesc[UIEditMenuConfiguration], x: ID, sourcePoint: CGPoint
  ): UIEditMenuConfiguration
    ## Creates a configuration identified by the presentation generation.
  proc identifier(self: UIEditMenuConfiguration): ID
    ## Borrows the presentation identifier.
  proc numberWithUnsignedInteger(
    class: typedesc[NSNumber], x: uint
  ): NSNumber
    ## Boxes the unsigned presentation generation.
  proc unsignedIntegerValue(self: NSNumber): uint
    ## Retrieves the original presentation generation.
  proc menuWithChildren(class: typedesc[UIMenu], x: NSArray): UIMenu
    ## Returns a menu containing the supplied items.
  proc children(self: UIMenu): NSArray
    ## Borrows the elements of a UIKit menu.
  proc action(self: UICommand): SEL
    ## Returns the responder selector invoked by a command.
  proc commandWithTitle(
    class: typedesc[UICommand], x: NSString, image: ID, action: SEL,
    propertyList: ID
  ): UICommand
    ## Creates a responder command when UIKit omits its suggested Paste.
  proc convertRect(self: UIView, x: CGRect, fromView: UIView): NSRect
    ## Converts the original editor bounds to the interaction host.
  proc actionWithTitle(
    class: typedesc[UIAction], x: NSString, image: ID, identifier: ID,
    handler: pointer
  ): UIAction
    ## Creates an action and copies its handler block.
  proc addCompletion(self: ID, x: pointer)
    ## Adds a copied block to the UIKit dismissal animator.

proc objc_setAssociatedObject(
  obj: ID, key: pointer, value: ID, policy: uint
) {.importc, cdecl, raises: [].}
  ## Retains the presentation identifier on its responder command.

proc objc_getAssociatedObject(obj: ID, key: pointer): ID {.
  importc, cdecl, raises: []
.}
  ## Retrieves the presentation that supplied a responder command.

proc objc_storeWeak(location: ptr ID, value: ID): ID {.
  importc, cdecl, raises: []
.}
  ## Sets the host reference so Objective-C clears it on deallocation.

proc objc_loadWeakRetained(location: ptr ID): ID {.
  importc, cdecl, raises: []
.}
  ## Borrows a live host with ownership for the duration of an update.

proc windyIosDismissTextEditMenu*() {.raises: [].} =
  ## Invalidates the current callback before dismissing its menu.
  if editMenuDelegate.int != 0:
    inc editMenu.generation
    editMenu.callback = nil
    editMenu.interaction.dismissMenu()

proc performAction(action: cint, generation: uint) =
  ## Runs an allowed action once for the presentation that created it.
  if generation != editMenu.generation or
    editMenu.callback == nil or action < 0 or action >= ActionTitles.len or
    (editMenu.actions and (1.cuint shl action)) == 0:
      return
  let callback = editMenu.callback
  windyIosDismissTextEditMenu()
  callback(action)

proc windyIosPerformMenuPaste*(responder, sender: ID): bool =
  ## Suppresses stale commands and dispatches a current menu's Paste once.
  let generation = objc_getAssociatedObject(sender, pasteGenerationKey.addr)
  if generation.int != 0 and
    generation.NSNumber.unsignedIntegerValue() != editMenu.generation:
      return true
  if not editMenu.hasPasteResponder or editMenu.callback == nil or
    (editMenu.actions and (1.cuint shl PasteAction)) == 0:
      return false
  let host = objc_loadWeakRetained(editMenu.host.addr)
  defer: host.release()
  if host.int != responder.int:
    return false
  performAction(PasteAction, editMenu.generation)
  true

proc suggestedPaste(items: NSArray): ID =
  ## Finds UIKit's original paste command within its suggested submenus.
  for i in 0'u ..< items.count():
    let item = items.objectAtIndex(i)
    if item.isKindOfClass(UIMenu.getClass()):
      let paste = suggestedPaste(item.UIMenu.children())
      if paste.int != 0:
        return paste
    elif item.isKindOfClass(UICommand.getClass()) and
      item.UICommand.action().int == s"paste:".int:
        return item

proc actionSelected(
  handler: ptr ObjcBlock[ActionCapture], item: UIAction
) {.cdecl.} =
  ## Applies the action associated with the copied UIKit block.
  performAction(handler.capture.action, handler.capture.generation)

proc menuForConfiguration(
  self: ID, cmd: SEL, interaction: UIEditMenuInteraction,
  configuration: UIEditMenuConfiguration, suggestedActions: NSArray
): UIMenu {.cdecl.} =
  ## Returns only the actions allowed by the active editor.
  let generation = configuration.identifier().NSNumber.unsignedIntegerValue()
  if generation != editMenu.generation or editMenu.callback == nil:
    return UIMenu.menuWithChildren(NSArray.array())
  let items = NSMutableArray.arrayWithCapacity(ActionTitles.len.uint)
  for action, title in ActionTitles:
    if (editMenu.actions and (1.cuint shl action)) == 0:
      continue
    if action == PasteAction and editMenu.hasPasteResponder:
      var paste = suggestedPaste(suggestedActions)
      if paste.int == 0:
        paste = UICommand.commandWithTitle(
          @title, ID(0), s"paste:", ID(0)
        ).ID
      const RetainNonatomic = 1'u
      objc_setAssociatedObject(
        paste, pasteGenerationKey.addr, configuration.identifier(), RetainNonatomic
      )
      items.addObject(paste)
      continue
    var handler: ObjcBlock[ActionCapture]
    handler.initBlock(cast[pointer](actionSelected), (action.cint, generation))
    let item = UIAction.actionWithTitle(@title, ID(0), ID(0), handler.addr)
    items.addObject(item.ID)
  UIMenu.menuWithChildren(NSArray(items.int))

proc targetRect(
  self: ID, cmd: SEL, interaction: UIEditMenuInteraction,
  configuration: UIEditMenuConfiguration
): CGRect {.cdecl.} =
  ## Positions the native menu around the custom editor's selected text.
  editMenu.bounds

proc dismissalCompleted(handler: ptr ObjcBlock[uint]) {.cdecl.} =
  ## Clears the current action after system-driven dismissal.
  if editMenu.generation == handler.capture:
    inc editMenu.generation
    editMenu.callback = nil

proc willDismissMenu(
  self: ID, cmd: SEL, interaction: UIEditMenuInteraction,
  configuration: UIEditMenuConfiguration, animator: ID
) {.cdecl.} =
  ## Leaves the tapped action valid until the dismissal animation ends.
  let generation = configuration.identifier().NSNumber.unsignedIntegerValue()
  var completion: ObjcBlock[uint]
  completion.initBlock(cast[pointer](dismissalCompleted), generation)
  animator.addCompletion(completion.addr)

proc initializeDelegate(): bool {.raises: [].} =
  ## Registers the edit menu delegate when the iOS 16 API is available.
  if editMenuDelegate.int != 0:
    return true
  let protocol = iosProtocol("UIEditMenuInteractionDelegate")
  if getClass(UIEditMenuInteraction).int == 0 or protocol.int == 0:
    return false

  let cls = objc_allocateClassPair(NSObject.getClass(), "WindyIosEditMenu")
  doAssert cls.int != 0
  doAssert class_addProtocol(cls, protocol)
  doAssert class_addMethod(
    cls, s"editMenuInteraction:menuForConfiguration:suggestedActions:",
    cast[IMP](menuForConfiguration), "@@:@@@"
  )
  doAssert class_addMethod(
    cls, s"editMenuInteraction:targetRectForConfiguration:",
    cast[IMP](targetRect), "{CGRect={CGPoint=dd}{CGSize=dd}}@:@@"
  )
  doAssert class_addMethod(
    cls, s"editMenuInteraction:willDismissMenuForConfiguration:animator:",
    cast[IMP](willDismissMenu), "v@:@@@"
  )
  objc_registerClassPair(cls)
  editMenuDelegate = cls.new()
  true

proc windyIosShowTextEditMenu*(
  host: pointer, x, y, width, height: float64, actions: cuint,
  callback: MenuAction, pasteResponder: pointer = nil
): cint {.raises: [].} =
  ## Presents the selection menu without taking keyboard ownership.
  if not NSThread.isMainThread():
    return 0
  windyIosDismissTextEditMenu()
  let
    originalView = cast[UIView](host)
    view =
      if pasteResponder == nil: originalView
      else: cast[UIView](pasteResponder)
  if view.window().int == 0 or callback == nil or (actions and ActionMask) == 0 or
    not initializeDelegate():
      return 0

  let previousHost = objc_loadWeakRetained(editMenu.host.addr)
  defer:
    previousHost.release()
  if previousHost.int != view.int:
    UIView(previousHost.int).removeInteraction(editMenu.interaction)
    discard objc_storeWeak(editMenu.host.addr, view.ID)
    editMenu.interaction.release()
    editMenu.interaction = UIEditMenuInteraction.alloc().initWithDelegate(
      editMenuDelegate
    )
    view.addInteraction(editMenu.interaction)

  editMenu.bounds = CGRect(
    origin: CGPoint(x: x, y: y),
    size: CGSize(width: max(1.0, width), height: max(1.0, height))
  )
  editMenu.hasPasteResponder = pasteResponder != nil
  if editMenu.hasPasteResponder:
    editMenu.bounds = view.convertRect(editMenu.bounds, originalView)
  editMenu.actions = actions and ActionMask
  editMenu.callback = callback
  let configuration = UIEditMenuConfiguration.configurationWithIdentifier(
    NSNumber.numberWithUnsignedInteger(editMenu.generation).ID,
    CGPoint(
      x: editMenu.bounds.origin.x + editMenu.bounds.size.width / 2,
      y: editMenu.bounds.origin.y + editMenu.bounds.size.height / 2
    )
  )
  editMenu.interaction.presentEditMenuWithConfiguration(configuration)
  1
