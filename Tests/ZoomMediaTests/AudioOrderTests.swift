import Testing

@testable import ZoomMedia

@Test func audioReordersAcrossSequenceWrapAndRejectsLateDuplicates() {
  var buffer = RTPJitterBuffer<String>()
  #expect(buffer.push(sequence: 65535, value: "first", now: 0) == ["first"])
  #expect(buffer.push(sequence: 1, value: "third", now: 1) == [])
  #expect(buffer.push(sequence: 0, value: "second", now: 2) == ["second", "third"])
  #expect(buffer.push(sequence: 0, value: "duplicate", now: 3) == [])
}

@Test func missingAudioDoesNotBlockNewerSpeechIndefinitely() {
  var buffer = RTPJitterBuffer<Int>()
  #expect(buffer.push(sequence: 10, value: 10, now: 0) == [10])
  #expect(buffer.push(sequence: 12, value: 12, now: 1) == [])
  #expect(buffer.push(sequence: 13, value: 13, now: 60_000_001) == [12, 13])
}
