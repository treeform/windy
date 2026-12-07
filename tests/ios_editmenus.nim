include ../src/windy/platforms/ios/editmenus

type UIButton = distinct int

const TouchUpInside = 1'u shl 6

objc:
  proc title(self: UIAction): NSString
    ## Borrows an action's display title.
  proc buttonWithType(class: typedesc[UIButton], x: int): UIButton
    ## Creates a native control that can invoke the generated action.
  proc addAction(self: UIButton, x: UIAction, forControlEvents: uint)
    ## Connects an action to a native control event.
  proc sendActionsForControlEvents(self: UIButton, x: uint)
    ## Invokes the action through its copied block.
  proc editMenuInteraction(
    self: ID, x: UIEditMenuInteraction,
    menuForConfiguration: UIEditMenuConfiguration, suggestedActions: NSArray
  ): UIMenu
    ## Requests the menu through the same selector UIKit invokes.
  proc editMenuInteraction(
    self: ID, x: UIEditMenuInteraction,
    targetRectForConfiguration: UIEditMenuConfiguration
  ): NSRect
    ## Requests the menu anchor rectangle through the delegate selector.

var
  actionCount: int
  lastAction = -1.cint

proc recordAction(action: cint) {.cdecl.} =
  ## Counts valid selections from the current native menu.
  inc actionCount
  lastAction = action

autoreleasepool:
  doAssert windyIosShowTextEditMenu(nil, 1, 2, 3, 4, 15, recordAction) == 0
  doAssert initializeDelegate()
  let host = UIView.new()
  discard objc_storeWeak(editMenu.host.addr, host.ID)
  let retainedHost = objc_loadWeakRetained(editMenu.host.addr)
  doAssert retainedHost.int == host.int
  retainedHost.release()
  host.release()
  doAssert objc_loadWeakRetained(editMenu.host.addr).int == 0

  let
    interaction = UIEditMenuInteraction.alloc().initWithDelegate(editMenuDelegate)
    bounds = CGRect(
      origin: CGPoint(x: 10, y: 20),
      size: CGSize(width: 30, height: 40)
    )
    configuration = UIEditMenuConfiguration.configurationWithIdentifier(
      NSNumber.numberWithUnsignedInteger(7).ID, CGPoint()
    )
  defer:
    interaction.release()
  editMenu.bounds = bounds
  editMenu.actions = 1'u32 or 8'u32
  editMenu.callback = recordAction
  editMenu.generation = 7

  let menu = editMenuDelegate.editMenuInteraction(
    interaction, configuration, NSArray.array()
  )
  doAssert menu.children().count() == 2
  doAssert $menu.children().objectAtIndex(0).UIAction.title() == "Copy"
  doAssert $menu.children().objectAtIndex(1).UIAction.title() == "Select All"
  doAssert editMenuDelegate.editMenuInteraction(interaction, configuration) ==
    bounds

  performAction(2, 7)
  performAction(0, 6)
  doAssert actionCount == 0
  let button = UIButton.buttonWithType(1)
  button.addAction(menu.children().objectAtIndex(0).UIAction, TouchUpInside)
  button.sendActionsForControlEvents(TouchUpInside)
  doAssert actionCount == 1 and lastAction == 0
  button.sendActionsForControlEvents(TouchUpInside)
  doAssert actionCount == 1

  let
    responder = UIView.new()
    systemCommand = UICommand.commandWithTitle(@"Paste", ID(0), s"paste:", ID(0))
    group = NSMutableArray.arrayWithCapacity(1)
    suggestions = NSMutableArray.arrayWithCapacity(1)
  defer: responder.release()
  group.addObject(systemCommand.ID)
  suggestions.addObject(UIMenu.menuWithChildren(group.int.NSArray).ID)
  discard objc_storeWeak(editMenu.host.addr, responder.ID)
  editMenu.hasPasteResponder = true
  editMenu.callback = recordAction
  editMenu.actions = 1'u32 shl PasteAction
  let current = UIEditMenuConfiguration.configurationWithIdentifier(
    NSNumber.numberWithUnsignedInteger(editMenu.generation).ID, CGPoint()
  )
  let paste = editMenuDelegate.editMenuInteraction(
    interaction, current, suggestions.int.NSArray
  ).children().objectAtIndex(0)
  doAssert paste.UICommand.action().int == s"paste:".int
  doAssert windyIosPerformMenuPaste(responder.ID, paste)
  doAssert actionCount == 2 and lastAction == PasteAction
  doAssert windyIosPerformMenuPaste(responder.ID, paste)
  doAssert actionCount == 2

  editMenu.callback = recordAction
  let generation = editMenu.generation
  windyIosDismissTextEditMenu()
  performAction(3, generation)
  doAssert actionCount == 2
  doAssert editMenuDelegate.editMenuInteraction(
    interaction, configuration, NSArray.array()
  ).children().count() == 0

echo "Native iOS edit menu actions and stale selection checks passed."
