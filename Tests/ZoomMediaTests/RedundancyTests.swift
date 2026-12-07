import Testing

@testable import ZoomMedia

@Test func redDeliversPrimaryOpusAndSkipsRedundantData() throws {
  #expect(try RTPRedundancy.primary([111, 0xf8, 0xff, 0xfe]) == [0xf8, 0xff, 0xfe])
  #expect(try RTPRedundancy.primary([0xef, 0, 0, 3, 111, 1, 2, 3, 4, 5, 6]) == [4, 5, 6])
  #expect(throws: MediaError.negotiationFailed) {
    try RTPRedundancy.primary([0xef, 0, 0, 50, 111, 1])
  }
  #expect(throws: MediaError.negotiationFailed) { try RTPRedundancy.primary([]) }
}
