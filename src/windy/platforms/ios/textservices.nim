import
  std/sets, ../../common, ../apple/foundation,
  clipboard, editmenus, protocols, textranges, uidefs

const
  CommandModifier = 1'u shl 20
  PasteKey = 0x19
  ShortcutModifiers = 0xf'u shl 17
  ControlModifier = 1'u shl 18
  ReturnKeyDefault = 0
  ReturnKeyDone = 9
  AutocapitalizationNone = 0
  TextTraitNo = 1

type
  NativeTextEdit* = proc(
    kind: cint, text: cstring, textLength: csize_t, start, length: int
  ) {.cdecl.}
  NativeTextKeyCallback* = proc(
    usage, pressed: cint, modifiers: uint
  ) {.cdecl.}

  UITextView = distinct int
  NSTextContainer = distinct int
  CALayer = distinct int
  NSDictionary = distinct int
  NSValue = distinct int
  NSNotification = distinct int
  NSNotificationCenter = distinct int

  EditorState = object
    fieldIdentity, publishedText, committedText: NSString
    publishedSelection, committedSelection: NSRange
    synchronizing, publishing, updatingMarkedText: bool
    keyboardWanted, keyboardNeedsReacquire, keyboardAcquisitionFailed: bool
    keyboardRetryUsed, keyboardRetryPending: bool
    pasteSender: ID
    receivedPaste: bool
    keyboardGeneration: uint
    keyboardFrame: CGRect
    editCallback: NativeTextEdit
    keyCallback: NativeTextKeyCallback
    routedKeys: HashSet[int]

var
  textView: UITextView
  textViewClass: Class
  editor: EditorState
  keyboardChanged: proc() {.cdecl.}
  textInputActive: bool

let
  UIKeyboardWillChangeFrameNotification {.importc.}: NSString
  UIKeyboardWillHideNotification {.importc.}: NSString
  UIKeyboardFrameEndUserInfoKey {.importc.}: NSString

objc:
  proc initWithFrame(
    self: UITextView, x: CGRect, textContainer: NSTextContainer
  ): UITextView
    ## Initializes UIKit's native editor without a custom text container.
  proc setDelegate(self: UITextView, x: ID)
    ## Sets the native text view's delegate.
  proc clearColor(class: typedesc[UIColor]): UIColor
    ## Returns UIKit's fully transparent color.
  proc setTextColor(self: UITextView, x: UIColor)
    ## Sets the editor's text color.
  proc setTintColor(self: UIView, x: UIColor)
    ## Sets the view's accent and selection tint.
  proc layer(self: UIView): CALayer
    ## Returns the view's backing layer.
  proc setOpacity(self: CALayer, x: float32)
    ## Sets the editor's layer opacity without hiding its responder.
  proc setScrollEnabled(self: UITextView, x: bool)
    ## Enables or disables the native text view's scrolling.
  proc setTextContainerInset(self: UITextView, x: UIEdgeInsets)
    ## Sets insets between the scroll view and its text container.
  proc textContainer(self: UITextView): NSTextContainer
    ## Returns the editor's text layout container.
  proc setLineFragmentPadding(self: NSTextContainer, x: float64)
    ## Sets horizontal padding around native text lines.
  proc setAutocorrectionType(self: UITextView, x: int)
    ## Selects the native keyboard's autocorrection policy.
  proc setAutocapitalizationType(self: UITextView, x: int)
    ## Selects the native keyboard's capitalization policy.
  proc setSmartQuotesType(self: UITextView, x: int)
    ## Sets the native keyboard's smart quote policy.
  proc setSmartDashesType(self: UITextView, x: int)
    ## Sets the native keyboard's smart dash policy.
  proc setSmartInsertDeleteType(self: UITextView, x: int)
    ## Sets the native keyboard's automatic spacing policy.
  proc setSpellCheckingType(self: UITextView, x: int)
    ## Sets the native keyboard's spell checking policy.
  proc setAccessibilityElementsHidden(self: UIView, x: bool)
    ## Controls whether accessibility exposes the view's children.
  proc setIsAccessibilityElement(self: UIView, x: bool)
    ## Controls whether accessibility exposes the view.
  proc isSecureTextEntry(self: UITextView): bool
    ## Checks whether the native editor is in secure entry mode.
  proc setSecureTextEntry(self: UITextView, x: bool)
    ## Sets the native editor's secure entry mode.
  proc setReturnKeyType(self: UITextView, x: int)
    ## Chooses the return key shown on the software keyboard.
  proc isFirstResponder(self: UIResponder): bool
    ## Checks whether UIKit has assigned keyboard ownership.
  proc reloadInputViews(self: UIResponder)
    ## Refreshes the active input views after input traits change.
  proc superview(self: UIView): UIView
    ## Borrows the parent of a native view.
  proc addSubview(self: UIView, x: UIView)
    ## Attaches a retained child to a UIKit view.
  proc removeFromSuperview(self: UIView)
    ## Removes a view from its current parent.
  proc setNeedsLayout(self: UIView)
    ## Schedules layout after keyboard occlusion changes.
  proc text(self: UITextView): NSString
    ## Borrows the current native text.
  proc setText(self: UITextView, x: NSString)
    ## Replaces native text with an application publication.
  proc selectedRange(self: UITextView): NSRange
    ## Returns the selection in native UTF-16 coordinates.
  proc setSelectedRange(self: UITextView, x: NSRange)
    ## Sets the native selection in UTF-16 coordinates.
  proc markedTextRange(self: UITextView): ID
    ## Borrows the range of active IME composition.
  proc unmarkText(self: UITextView)
    ## Ends native marked text and commits the current composition.
  proc copy(self: NSString): NSString
    ## Returns an owned immutable copy of a string.
  proc stringWithUTF8String(class: typedesc[NSString], x: cstring): NSString
    ## Creates a borrowed Cocoa string from a null-terminated field identity.
  proc defaultCenter(class: typedesc[NSNotificationCenter]): NSNotificationCenter
    ## Returns Foundation's process-wide notification center.
  proc addObserver(
    self: NSNotificationCenter, x: ID, selector: SEL, name: NSString,
    object_mangle: ID
  )
    ## Observes a UIKit notification through a runtime-registered method.
  proc removeObserver(self: NSNotificationCenter, x: ID)
    ## Cancels notification subscriptions for a text view.
  proc userInfo(self: NSNotification): NSDictionary
    ## Borrows the dictionary carrying keyboard notification details.
  proc objectForKey(self: NSDictionary, x: NSString): NSValue
    ## Borrows the native value attached to a notification key.
  proc CGRectValue(self: NSValue): NSRect
    ## Extracts the keyboard's screen rectangle from a notification.
  proc coordinateSpace(self: UIScreen): ID
    ## Returns the screen coordinate space used by keyboard notifications.
  proc convertRect(self: UIView, x: CGRect, fromCoordinateSpace: ID): NSRect
    ## Converts a keyboard rectangle to the native view's coordinates.

proc CGRectIsEmpty(rect: CGRect): bool {.importc, cdecl.}
  ## Tests for a rectangle with no area.
proc CGRectIsNull(rect: CGRect): bool {.importc, cdecl.}
  ## Tests for the result of a missing intersection.
proc CGRectGetMaxY(rect: CGRect): float64 {.importc, cdecl.}
  ## Returns a rectangle's largest vertical coordinate.
proc CGRectIntersection(left, right: CGRect): CGRect {.importc, cdecl.}
  ## Finds the overlap of two rectangles in the same coordinate space.
proc setString(target: var NSString, value: NSString) =
  ## Replaces an owned string with an immutable copy of the new value.
  let owned = value.copy()
  target.release()
  target = owned

proc invalidateKeyboardRequest() =
  ## Cancels a deferred request without discarding the text or selection.
  inc editor.keyboardGeneration
  editor.keyboardRetryUsed = false
  editor.keyboardRetryPending = false

proc retryKeyboard(context: pointer) {.cdecl.} =
  ## Retries a rejected request once on UIKit's main queue.
  if textView.int == 0 or not textInputActive or not editor.keyboardWanted or
      not editor.keyboardRetryPending or
      editor.keyboardGeneration != cast[uint](context):
    return
  editor.keyboardRetryPending = false
  let responder = textView.int.UIResponder
  # UIKit can retain a stale responder flag while activation is settling.
  if responder.isFirstResponder():
    discard responder.resignFirstResponder()
  if responder.becomeFirstResponder():
    editor.keyboardAcquisitionFailed = false
    editor.keyboardRetryUsed = false

proc acquireKeyboard() =
  ## Requests keyboard ownership and retries once when UIKit rejects it.
  if not textInputActive or not editor.keyboardWanted or
      editor.fieldIdentity.length == 0 or editor.keyboardRetryPending:
    return
  let
    responder = textView.int.UIResponder
    reacquire = editor.keyboardNeedsReacquire
  editor.keyboardNeedsReacquire = false
  if reacquire:
    discard responder.resignFirstResponder()
  if not reacquire and not editor.keyboardAcquisitionFailed and
    responder.isFirstResponder():
      return
  if responder.becomeFirstResponder():
    editor.keyboardAcquisitionFailed = false
    editor.keyboardRetryUsed = false
    return
  editor.keyboardAcquisitionFailed = true
  if editor.keyboardRetryUsed:
    return
  editor.keyboardRetryUsed = true
  editor.keyboardRetryPending = true
  dispatchAsyncMain(cast[pointer](editor.keyboardGeneration), retryKeyboard)

proc keyboardFrameChanged(
  self: UITextView, cmd: SEL, notification: NSNotification
) {.cdecl.} =
  ## Tracks the keyboard in screen coordinates through view layout changes.
  if self.int == textView.int:
    let box = notification.userInfo().objectForKey(UIKeyboardFrameEndUserInfoKey)
    editor.keyboardFrame = if box.int != 0: box.CGRectValue() else: CGRect()
    self.int.UIView.superview().setNeedsLayout()
    if keyboardChanged != nil:
      keyboardChanged()

proc keyboardHidden(
  self: UITextView, cmd: SEL, notification: NSNotification
) {.cdecl.} =
  ## Clears the keyboard occlusion when UIKit dismisses the keyboard.
  if self.int == textView.int:
    editor.keyboardFrame = CGRect()
    self.int.UIView.superview().setNeedsLayout()
    if keyboardChanged != nil:
      keyboardChanged()

proc publishChanges(self: UITextView) =
  ## Reports UTF-8 edits and selection changes after marked text commits.
  if self.int != textView.int or editor.synchronizing or editor.publishing or
      editor.editCallback == nil or not editor.keyboardWanted or
      editor.fieldIdentity.length == 0 or editor.updatingMarkedText or
      self.markedTextRange().int != 0:
    return
  editor.publishing = true
  defer: editor.publishing = false
  let
    identity = editor.fieldIdentity.retain()
    edit = editor.editCallback
    before = editor.committedText.retain()
    actual = self.text()
    after = if actual.int != 0: actual.retain() else: (@"").retain()
    selection = self.selectedRange()
    changed = not before.isEqualToString(after)
    selectionChanged = editor.committedSelection != selection
  defer:
    identity.release()
    before.release()
    after.release()
  editor.committedText.setString(after)
  editor.committedSelection = selection
  if changed:
    let
      ranges = windyTextDifference(before, after)
      replacement = after.substringWithRange(ranges.newRange)
      bytes = replacement.dataUsingEncoding(NSUTF8StringEncoding)
      start = windyRuneOffset(before, ranges.oldRange.location)
      length = windyRuneOffset(
        before, ranges.oldRange.location + ranges.oldRange.length
      ) - start
    edit(0, cast[cstring](bytes.bytes()), bytes.length(), start, length)
  if (changed or selectionChanged) and editor.editCallback == edit and
    editor.fieldIdentity.isEqualToString(identity):
      let
        start = windyRuneOffset(after, selection.location)
        finish = windyRuneOffset(after, selection.location + selection.length)
      edit(1, nil, 0, start, finish - start)

proc editorDidChange(self: UITextView, cmd: SEL, view: UITextView) {.cdecl.} =
  ## Publishes typing, paste, selection, and other UIKit edits.
  self.publishChanges()

proc hitEditor(
  self: UITextView, cmd: SEL, point: CGPoint, event: UIEvent
): bool {.cdecl.} =
  ## Lets the application's own controls receive pointer input.
  false

proc windyIosPasteResponder*(host: pointer): pointer =
  ## Borrows the focused text responder belonging to the given host.
  if textInputActive and editor.keyboardWanted and
    editor.fieldIdentity.length > 0 and
    textView.int.UIView.superview().int == cast[int](host) and
    textView.int.UIResponder.isFirstResponder():
      return cast[pointer](textView.int)

proc windyIosPasteText*(host: pointer): bool =
  ## Lets UITextView paste text into its selection and publish the native edit.
  if windyIosPasteResponder(host) == nil or
    not UIPasteboard.generalPasteboard().hasStrings():
      return false
  editor.receivedPaste = true
  var parent = objc_super(
    receiver: textView.ID, super_class: UITextView.getClass()
  )
  let send = cast[proc(parent: ptr objc_super, cmd: SEL, sender: ID) {.
    cdecl
  .}](objc_msgSendSuper)
  send(parent.addr, s"paste:", editor.pasteSender)
  true

proc pasteEditor(self: UITextView, cmd: SEL, sender: ID) {.cdecl.} =
  ## Offers the standard Paste gesture to the application's editing hooks.
  if self.int != textView.int or not textInputActive or
    not editor.keyboardWanted or not self.int.UIResponder.isFirstResponder():
      return
  let previousSender = editor.pasteSender
  editor.pasteSender = sender
  defer: editor.pasteSender = previousSender
  if windyIosPerformMenuPaste(self.ID, sender):
    return
  let key = editor.keyCallback
  if key != nil:
    key(PasteKey, 1, CommandModifier)
    let hardwareCommand = 0xe3 in editor.routedKeys or 0xe7 in editor.routedKeys
    key(PasteKey, 0, if hardwareCommand: CommandModifier else: 0)
  else:
    discard windyIosPasteText(cast[pointer](self.int.UIView.superview()))

proc editorAction(
  self: UITextView, cmd, action: SEL, sender: ID
): bool {.cdecl.} =
  ## Disables native selection and clipboard actions for secure text.
  if self.isSecureTextEntry() and
    action.int in [s"copy:".int, s"cut:".int, s"select:".int, s"selectAll:".int]:
      return false
  if action.int == s"paste:".int and self.int == textView.int and
    textInputActive and editor.keyboardWanted and
    (UIPasteboard.generalPasteboard().hasStrings() or
      windyIosHasClipboardImage() != 0):
      return true
  var parent = objc_super(receiver: self.int.ID, super_class: UITextView.getClass())
  let send = cast[proc(parent: ptr objc_super, cmd, action: SEL, sender: ID): bool {.
    cdecl
  .}](objc_msgSendSuper)
  send(parent.addr, cmd, action, sender)

proc finishComposition(self: UITextView, cmd: SEL) {.cdecl.} =
  ## Publishes a committed edit even when UIKit omits a delegate notification.
  var parent = objc_super(receiver: self.int.ID, super_class: UITextView.getClass())
  let send = cast[proc(parent: ptr objc_super, cmd: SEL) {.cdecl.}](objc_msgSendSuper)
  send(parent.addr, cmd)
  self.publishChanges()

proc updateComposition(
  self: UITextView, cmd: SEL, marked: NSString, selection: NSRange
) {.cdecl.} =
  ## Suppresses UIKit delegate events until the marked range is installed.
  var parent = objc_super(receiver: self.int.ID, super_class: UITextView.getClass())
  let send = cast[proc(
    parent: ptr objc_super, cmd: SEL, marked: NSString, selection: NSRange
  ) {.cdecl.}](objc_msgSendSuper)
  editor.updatingMarkedText = true
  send(parent.addr, cmd, marked, selection)
  editor.updatingMarkedText = false
  self.publishChanges()

proc insertEditorText(self: UITextView, cmd: SEL, text: NSString) {.cdecl.} =
  ## Leaves Return and Tab available as application shortcuts.
  if self.int == textView.int and self.markedTextRange().int == 0:
    let tab = text.isEqualToString(@"\t")
    if tab or text.isEqualToString(@"\n") or text.isEqualToString(@"\r"):
      let key = editor.keyCallback
      if key != nil:
        let usage = if tab: 0x2b.cint else: 0x28.cint
        key(usage, 1, uint.high)
        key(usage, 0, uint.high)
      return
  var parent = objc_super(receiver: self.int.ID, super_class: UITextView.getClass())
  let send = cast[proc(parent: ptr objc_super, cmd: SEL, text: NSString) {.
    cdecl
  .}](objc_msgSendSuper)
  send(parent.addr, cmd, text)
  self.publishChanges()

proc deleteEditorText(self: UITextView, cmd: SEL) {.cdecl.} =
  ## Lets UIKit delete whole grapheme clusters or selected text.
  var parent = objc_super(receiver: self.int.ID, super_class: UITextView.getClass())
  let send = cast[proc(parent: ptr objc_super, cmd: SEL) {.cdecl.}](objc_msgSendSuper)
  send(parent.addr, cmd)
  self.publishChanges()

proc windyIosPasteShortcut*(usage: int, modifiers: uint): bool =
  ## Recognizes unmodified Command-V without treating Caps Lock as a modifier.
  usage == PasteKey and (modifiers and ShortcutModifiers) == CommandModifier

proc forwardedPresses(self: UITextView, presses: NSSet, pressed: bool): NSSet =
  ## Routes application shortcuts and preserves UIKit's native text behavior.
  if self.int != textView.int:
    return presses
  let forwarded = NSMutableSet.setWithCapacity(presses.count())
  let items = presses.allObjects()
  for index in 0'u ..< items.count():
    let
      press = items.objectAtIndex(index).int.UIPress
      key = press.key()
      usage = key.keyCode()
      flags = key.modifierFlags()
      shortcut = (flags and (CommandModifier or ControlModifier)) != 0
      modifier = usage in 0xe0 .. 0xe7
      navigation = usage in 0x4a .. 0x52 and usage notin [0x4c, 0x4f, 0x50]
      returnKey = usage in [0x28, 0x58] and self.markedTextRange().int == 0
      control = usage in [0x29, 0x2b]
      release = not pressed and usage in editor.routedKeys
    # UIKit recognizes Command-V on its own responder as a user paste gesture.
    let systemPaste = usage == PasteKey and
      ((pressed and windyIosPasteShortcut(usage, flags) and
        self.int.UIResponder.isFirstResponder()) or (not pressed and not release))
    if key.int == 0 or editor.keyCallback == nil or systemPaste or
      not (shortcut or modifier or navigation or returnKey or control or release):
        forwarded.addObject(press.int.ID)
        continue
    if pressed:
      editor.routedKeys.incl usage
    else:
      editor.routedKeys.excl usage
    editor.keyCallback(usage.cint, pressed.cint, flags)
  forwarded

proc editorPresses(
  self: UITextView, cmd: SEL, presses: NSSet, event: UIEvent
) {.cdecl.} =
  ## Forwards unhandled hardware keys to UITextView's implementation.
  let forwarded = self.forwardedPresses(
    presses, cmd.int == s"pressesBegan:withEvent:".int
  )
  if forwarded.count() > 0:
    var parent = objc_super(receiver: self.int.ID, super_class: UITextView.getClass())
    let send = cast[proc(
      parent: ptr objc_super, cmd: SEL, presses: NSSet, event: UIEvent
    ) {.cdecl.}](objc_msgSendSuper)
    send(parent.addr, cmd, forwarded, event)

proc registerTextViewClass(): Class =
  ## Registers the invisible native text responder the same way as other views.
  if textViewClass.int != 0:
    return textViewClass
  let cls = objc_allocateClassPair(UITextView.getClass(), "WindyIosTextView", 0)
  if cls.int == 0:
    raise newException(WindyError, "Could not create Windy's iOS text view class")
  let protocol = iosProtocol("UITextViewDelegate")
  if protocol.int == 0 or not class_addProtocol(cls, protocol):
    raise newException(WindyError, "Could not adopt UITextViewDelegate")
  template add(selector, encoding: string, handler: untyped) =
    if not class_addMethod(cls, s(selector), cast[IMP](handler), encoding):
      raise newException(WindyError, "Could not register selector: " & selector)
  add("pointInside:withEvent:", "B@:{CGPoint=dd}@", hitEditor)
  add("paste:", "v@:@", pasteEditor)
  add("canPerformAction:withSender:", "B@::@", editorAction)
  add("windyKeyboardFrameChanged:", "v@:@", keyboardFrameChanged)
  add("windyKeyboardHidden:", "v@:@", keyboardHidden)
  add("textViewDidChange:", "v@:@", editorDidChange)
  add("textViewDidChangeSelection:", "v@:@", editorDidChange)
  add("unmarkText", "v@:", finishComposition)
  add("setMarkedText:selectedRange:", "v@:@{_NSRange=QQ}", updateComposition)
  add("insertText:", "v@:@", insertEditorText)
  add("deleteBackward", "v@:", deleteEditorText)
  add("pressesBegan:withEvent:", "v@:@@", editorPresses)
  add("pressesEnded:withEvent:", "v@:@@", editorPresses)
  add("pressesCancelled:withEvent:", "v@:@@", editorPresses)
  objc_registerClassPair(cls)
  textViewClass = cls
  cls

proc newTextView(cls: Class): UITextView =
  ## Creates and configures the current native text responder.
  let center = NSNotificationCenter.defaultCenter()
  if textView.int != 0:
    let old = textView
    textView = 0.UITextView
    center.removeObserver(old.int.ID)
    old.setDelegate(0.ID)
    old.int.UIView.removeFromSuperview()
    old.release()
  editor.fieldIdentity.release()
  editor.publishedText.release()
  editor.committedText.release()
  editor = EditorState(keyboardGeneration: editor.keyboardGeneration + 1)
  result = cls.alloc().int.UITextView.initWithFrame(CGRect(), 0.NSTextContainer)
  if result.int == 0:
    raise newException(WindyError, "Could not initialize Windy's iOS text view")
  textView = result
  let
    view = result.int.UIView
    clear = UIColor.clearColor()
  result.setDelegate(result.int.ID)
  view.setBackgroundColor(clear)
  result.setTextColor(clear)
  view.setTintColor(clear)
  # Hide multicolored emoji without disabling the native responder.
  view.layer().setOpacity(0)
  result.setScrollEnabled(false)
  result.setTextContainerInset(UIEdgeInsets())
  result.textContainer().setLineFragmentPadding(0)
  result.setAutocorrectionType(TextTraitNo)
  result.setAutocapitalizationType(AutocapitalizationNone)
  result.setSmartQuotesType(TextTraitNo)
  result.setSmartDashesType(TextTraitNo)
  result.setSmartInsertDeleteType(TextTraitNo)
  result.setSpellCheckingType(TextTraitNo)
  view.setAccessibilityElementsHidden(true)
  view.setIsAccessibilityElement(false)
  editor.fieldIdentity.setString(@"")
  editor.publishedText.setString(@"")
  editor.committedText.setString(@"")
  center.addObserver(
    result.int.ID,
    s"windyKeyboardFrameChanged:",
    UIKeyboardWillChangeFrameNotification,
    0.ID
  )
  center.addObserver(
    result.int.ID, s"windyKeyboardHidden:", UIKeyboardWillHideNotification, 0.ID
  )

proc ensureTextView() =
  ## Creates the editor before observing keyboard transitions.
  if textView.int == 0:
    discard newTextView(registerTextViewClass())

proc windyIosSetTextInputState*(
  host: pointer, identity, text: cstring, textLength: csize_t,
  selectionStart, selectionEnd: int, x, y, width, height: float64,
  multiline, password: cint, edit: NativeTextEdit, key: NativeTextKeyCallback
) =
  ## Mirrors the application's editor while preserving UIKit's marked text.
  autoreleasepool:
    let
      view = cast[UIView](host)
      field = if identity == nil: @"" else: NSString.stringWithUTF8String(identity)
    if view.int == 0 or field.length == 0:
      if textView.int != 0:
        invalidateKeyboardRequest()
        editor.keyboardWanted = false
        editor.synchronizing = true
        discard textView.int.UIResponder.resignFirstResponder()
        editor.fieldIdentity.setString(@"")
        textView.setText(@"")
        editor.publishedText.setString(@"")
        editor.committedText.setString(@"")
        editor.publishedSelection = NSRange()
        editor.committedSelection = NSRange()
        editor.editCallback = nil
        editor.keyCallback = nil
        editor.synchronizing = false
      return
    # UIKit can complete a paste after focus moves to another field.
    if editor.receivedPaste and
      (not editor.fieldIdentity.isEqualToString(field) or
        textView.int.UIView.superview().int != view.int):
        discard newTextView(registerTextViewClass())
    ensureTextView()
    let
      native = textView.int.UIView
      responder = textView.int.UIResponder
      changedHost = native.superview().int != view.int
    if changedHost:
      view.addSubview(native)
    editor.synchronizing = true
    let
      secure = password != 0
      traitsChanged = textView.isSecureTextEntry() != secure
      changedField = not editor.fieldIdentity.isEqualToString(field)
    textView.setSecureTextEntry(secure)
    if changedField or changedHost:
      invalidateKeyboardRequest()
    let
      owned = NSString.alloc().initWithBytes(
        cast[pointer](text), textLength, NSUTF8StringEncoding
      )
      value = if owned.int != 0: owned else: @""
      start = windyUtf16Offset(value, selectionStart)
      finish = windyUtf16Offset(value, max(selectionStart, selectionEnd))
      selection = NSRange(location: start, length: finish - start)
      changedModel = not editor.publishedText.isEqualToString(value) or
        editor.publishedSelection != selection
    defer: owned.release()
    # Identical editor snapshots preserve ongoing IME composition.
    if changedField or (changedModel and not editor.publishing):
      textView.unmarkText()
      editor.fieldIdentity.setString(field)
      if not textView.text().isEqualToString(value):
        textView.setText(value)
      textView.setSelectedRange(selection)
      editor.committedText.setString(value)
      editor.committedSelection = selection
      editor.publishedText.setString(value)
      editor.publishedSelection = selection
    editor.editCallback = edit
    editor.keyCallback = key
    native.setFrame(CGRect(
      origin: CGPoint(x: x, y: y),
      size: CGSize(width: max(width, 1.0), height: max(height, 1.0))
    ))
    textView.setReturnKeyType(if multiline != 0: ReturnKeyDefault else: ReturnKeyDone)
    editor.synchronizing = false
    if traitsChanged and responder.isFirstResponder():
      responder.reloadInputViews()

proc windyIosSetTextKeyboardVisible*(visible: cint): cint =
  ## Transfers keyboard ownership when a native text editor is active.
  if textView.int == 0:
    return
  let wanted = visible != 0
  if editor.keyboardWanted != wanted:
    invalidateKeyboardRequest()
  editor.keyboardWanted = wanted
  if editor.fieldIdentity.length == 0:
    return
  if wanted:
    acquireKeyboard()
  elif textView.int.UIResponder.isFirstResponder():
    discard textView.int.UIResponder.resignFirstResponder()
  1

proc windyIosSetTextInputActive*(active: cint) =
  ## Invalidates stale responder ownership on UIKit scene transitions.
  if textInputActive == (active != 0):
    return
  textInputActive = active != 0
  invalidateKeyboardRequest()
  if not textInputActive:
    if textView.int != 0:
      editor.keyboardNeedsReacquire = true
      discard textView.int.UIResponder.resignFirstResponder()
      editor.keyboardFrame = CGRect()
      textView.int.UIView.superview().setNeedsLayout()
    if keyboardChanged != nil:
      keyboardChanged()

proc windyIosKeyboardInset*(host: pointer): float64 =
  ## Measures the bottom-docked keyboard's impact on the viewport.
  let
    view = cast[UIView](host)
    window = view.window()
  if window.int == 0 or CGRectIsEmpty(editor.keyboardFrame):
    return
  let
    bounds = view.bounds()
    keyboard = view.convertRect(editor.keyboardFrame, window.screen().coordinateSpace())
    overlap = CGRectIntersection(bounds, keyboard)
  if CGRectIsNull(overlap) or CGRectGetMaxY(overlap) < CGRectGetMaxY(bounds) - 1 or
    overlap.size.width < bounds.size.width * 0.8:
      return
  overlap.size.height

proc windyIosObserveKeyboard*(changed: proc() {.cdecl.}) =
  ## Registers a keyboard observer even before the first editor gets focus.
  keyboardChanged = changed
  ensureTextView()
