// Render the current PillView with a deterministic voice session, keeping
// the mascot on its own layer for the jump out of the capsule.
class SuggestionModel: ObservableObject {
    struct Entry { var text:String }
    func clear() {}
    func pick(orFirst:Bool) -> Entry? {nil}
    func move(_ n:Int) -> Bool {false}
}
class SkyDriveViewModel: ObservableObject {
    enum Phase {case idle,thinking,acting,awaitingConfirmation}
    enum UI {case idle,running,error}
    enum Result {case succeeded}
    struct Trace {var status:Result}
    var traces=[Trace]()
    var agentPhase=Phase.idle, uiState=UI.idle, inputText="", interimTranscript=""
    var isListening=true, isStartingVoice=false, voiceSessionActive=true, connectionSlow=false
    var timerEnd:Date?, stepCaption:String?, undoTitle:String?
    var stepIndex=0, stepTotal=0
    func executeCurrentInput() {}
    func stopListeningIfActive() {}
    func undoLast() {}
}
struct AgentOrb: View {
    enum Mood { case idle, listening, thinking, slow, working, done, error, waiting }
    var mood:Mood, reducedMotion:Bool, size:CGFloat
    var body: some View {Color.clear.frame(width:size,height:size)}
}
@MainActor
func panels() throws {
    for (i,line) in ["","Проанализируй","Проанализируй последние","Проанализируй последние новости","Проанализируй последние новости Apple","Думаю","Открываю Safari","Ищу новости","Читаю Apple Newsroom","Сверяю с TechCrunch","Собираю главное","Готово"].enumerated() {
        let state=PillState()
        state.isExpanded=true
        let vm=SkyDriveViewModel()
        if i<5 { vm.interimTranscript=line }
        else {
            vm.isListening=false
            vm.agentPhase=i==5 ? .thinking : .acting
            vm.stepCaption=line
            if (6...10).contains(i) {vm.stepIndex=i-6; vm.stepTotal=5}
        }
        let view=PillView(viewModel:vm,state:state,suggestions:SuggestionModel(),onMic:{},onClose:{},onExpand:{},onCompactHover:{_ in})
        let render=ImageRenderer(content:view.frame(width:380,height:44).environment(\.colorScheme,.light).tint(.blue))
        render.scale=6
        if let img=render.cgImage {try save(img,"panel\(i)")}
    }
}
