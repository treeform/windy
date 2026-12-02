import ../apple/objc

export NSRange

objc:
  proc length*(self: NSString): uint
    ## Returns the string length in UTF-16 code units.
  proc characterAtIndex(self: NSString, x: uint): uint16
    ## Returns a single UTF-16 code unit.
  proc substringWithRange*(self: NSString, x: NSRange): NSString
    ## Returns the substring in the given UTF-16 range.
  proc isEqualToString*(self: NSString, x: NSString): bool
    ## Tests whether the strings contain the same code units.

proc isHighSurrogate(unit: uint16): bool =
  ## Identifies the leading code unit of a surrogate pair.
  unit >= 0xd800'u16 and unit <= 0xdbff'u16

proc isLowSurrogate(unit: uint16): bool =
  ## Identifies the trailing code unit of a surrogate pair.
  unit >= 0xdc00'u16 and unit <= 0xdfff'u16

proc windyUtf16Offset*(text: NSString, runes: int): uint =
  ## Maps a clamped Unicode scalar offset to a UTF-16 offset.
  let length = text.length
  for _ in 0 ..< runes:
    if result >= length:
      break
    let unit = text.characterAtIndex(result)
    inc result
    if unit.isHighSurrogate and result < length and
      text.characterAtIndex(result).isLowSurrogate:
        inc result

proc windyRuneOffset*(text: NSString, utf16: uint): int =
  ## Maps a clamped UTF-16 offset to a Unicode scalar offset.
  let limit = min(utf16, text.length)
  var offset: uint
  while offset < limit:
    let unit = text.characterAtIndex(offset)
    inc offset
    if unit.isHighSurrogate and offset < limit and
      text.characterAtIndex(offset).isLowSurrogate:
        inc offset
    inc result

proc windyTextDifference*(
  before, after: NSString
): tuple[oldRange, newRange: NSRange] =
  ## Finds the changed UTF-16 ranges without splitting surrogate pairs.
  let
    beforeLength = before.length
    limit = min(beforeLength, after.length)
  var prefix: uint
  while prefix < limit and
    before.characterAtIndex(prefix) == after.characterAtIndex(prefix):
      inc prefix
  if prefix > 0 and prefix < beforeLength and
    before.characterAtIndex(prefix - 1).isHighSurrogate:
      dec prefix

  var
    oldEnd = beforeLength
    newEnd = after.length
  while oldEnd > prefix and newEnd > prefix and
    before.characterAtIndex(oldEnd - 1) == after.characterAtIndex(newEnd - 1):
      dec oldEnd
      dec newEnd
  if oldEnd < beforeLength and oldEnd > prefix and
    before.characterAtIndex(oldEnd).isLowSurrogate:
      inc oldEnd
      inc newEnd

  (
    NSRange(location: prefix, length: oldEnd - prefix),
    NSRange(location: prefix, length: newEnd - prefix)
  )
