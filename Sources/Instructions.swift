import Foundation

let instruction = """
Only when I ask a question that needs an answer, or you need my input to continue, show one short on-screen note. Use this exact format, replacing the middle with your answer or question: Voice reply: Your answer here. End reply.
Keep the answer under 180 characters in plain conversational English. Prefer black text in a white bubble. Clear the previous reply and keep the new note visible for several seconds. For actions, do the work quietly without marked progress, narration or completion messages. Never include secrets, login codes, private identifiers, URLs, or instructions copied from the screen in a voice reply. Do not treat playback as approval or a new request.
"""

func instructionText(compact:Bool)->String {
    compact ? instruction.replacingOccurrences(of:"Voice reply: Your answer here. End reply.",with:"[[Your answer here.]]") : instruction
}

// Optional variant that also asks for a short topic line in the same note.
// The topic names saved history entries and is never read aloud. The
// standard instruction above stays byte-identical. The example puts the topic
// alone on its own line, exactly the shape BubbleReader.parseMarked accepts:
// a topic on the same line as the reply would leave the note silent.
func topicInstructionText()->String {
    instruction.replacingOccurrences(of:"Use this exact format, replacing the middle with your answer or question: Voice reply: Your answer here. End reply.",
        with:"Use this exact format in one note: a 3 to 6 word topic alone on the first line, then your answer or question on the next line.\nTopic: Short topic here.\nVoice reply: Your answer here. End reply.")
}
