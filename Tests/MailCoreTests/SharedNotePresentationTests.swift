import Testing
@testable import MailCore
@testable import MailUI

@Suite struct SharedNotePresentationTests {
    @Test func tagOnlyKnownMembersAndNeverAnEmailAddress() {
        let body = "Hi, @Sam! (@sam), @lee-2: bring books. See kim@school.org or @school.org and @albert."
        #expect(SharedNotePresentation.mentions(in: body, members: ["sam", "lee-2", "school", "al"]) == ["lee-2", "sam"])
    }

    @Test func authorsDistinguishParentsAndTheirAgents() {
        #expect(SharedNotePresentation.author("member:sam", me: "sam") == "You")
        #expect(SharedNotePresentation.author("member:lee", me: "sam") == "Lee")
        #expect(SharedNotePresentation.author("agent:sam:key:phone", me: "sam") == "Your agent · phone")
        #expect(SharedNotePresentation.author("agent:lee:key:school", me: "sam") == "Lee’s agent · school")
        #expect(SharedNotePresentation.author("server", me: "sam") == "Courier")
    }

    @Test func draftCreditsTheLatestSave() {
        #expect(SharedNotePresentation.draft("member:lee", me: "sam") == "Lee saved the latest draft")
        #expect(SharedNotePresentation.draft("member:lee", me: "lee") == "You saved the latest draft")
        #expect(SharedNotePresentation.draft("agent:lee:key:phone", me: "sam") == "Lee’s agent saved the latest draft")
    }

    @Test func mentionOutranksUnseenAndAReplyDoesNotResolveIt() {
        func label(_ unseen: Bool, _ tagged: Bool) -> String? {
            let row = CollaborationThread(id: "t", unseenByAnyone: unseen, needsYou: tagged,
                                          latestMentionId: tagged ? "n" : nil, notes: [], replyBy: "member:sam")
            return SharedNotePresentation.attention(row, compact: true)
        }
        #expect(label(true, true) == "Tagged you")
        #expect(label(false, true) == "Tagged you")
        #expect(label(true, false) == "Unseen")
        #expect(label(false, false) == nil)
    }
}
