import
  windy/platforms/apple/objc,
  windy/platforms/ios/textranges

{.passL: "-framework Foundation".}

objc:
  proc stringByReplacingCharactersInRange(
    self: NSString, x: NSRange, withString: NSString
  ): NSString
    ## Replaces the specified UTF-16 range with the given string.
  proc dataUsingEncoding(self: NSString, x: uint): ID
    ## Encodes the string in the requested encoding.

proc verifyEdit(
  before, after: string,
  start, length: int,
  replacement: string
) =
  ## Checks scalar offsets and reconstruction through Foundation.
  let
    source = @before
    target = @after
    (oldRange, newRange) = windyTextDifference(source, target)
  doAssert windyRuneOffset(source, oldRange.location) == start
  doAssert windyRuneOffset(source, oldRange.location + oldRange.length) -
    start == length
  doAssert target.substringWithRange(newRange).isEqualToString(@replacement)
  doAssert source.stringByReplacingCharactersInRange(
    oldRange, @replacement
  ).isEqualToString(target)

autoreleasepool:
  verifyEdit("a😀b", "a🧪b", 1, 1, "🧪")
  verifyEdit("a界b", "a界😀b", 2, 0, "😀")
  verifyEdit("a😀界b", "a界b", 1, 1, "")
  verifyEdit("a𐐀b", "a𠀀b", 1, 1, "𠀀")
  verifyEdit("café", "café", 3, 2, "é")
  verifyEdit("", "你好\n😀", 0, 0, "你好\n😀")
  verifyEdit("😀", "", 0, 1, "")

  const
    Utf8Encoding = 4'u
    Parts = ["", "a", "界", "😀", "𐐀", "𠀀", "é", "👨‍👩‍👧"]
  for left in Parts:
    for right in Parts:
      let
        before = @(left & right)
        runes = windyRuneOffset(before, before.length)
      for index in 0 .. runes:
        doAssert windyRuneOffset(before, windyUtf16Offset(before, index)) ==
          index
      doAssert windyUtf16Offset(before, -1) == 0
      doAssert windyUtf16Offset(before, runes + 10) == before.length
      doAssert windyRuneOffset(before, before.length + 10) == runes
      for replacement in Parts:
        let
          after = @(right & replacement)
          (oldRange, newRange) = windyTextDifference(before, after)
          inserted = after.substringWithRange(newRange)
          oldEnd = oldRange.location + oldRange.length
        doAssert before.stringByReplacingCharactersInRange(
          oldRange, inserted
        ).isEqualToString(after)
        doAssert inserted.dataUsingEncoding(Utf8Encoding).int != 0
        doAssert windyUtf16Offset(
          before, windyRuneOffset(before, oldRange.location)
        ) == oldRange.location
        doAssert windyUtf16Offset(before, windyRuneOffset(before, oldEnd)) ==
          oldEnd

echo "iOS native Unicode ranges and edits passed"
