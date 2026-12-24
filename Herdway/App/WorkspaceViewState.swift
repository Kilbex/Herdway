import Foundation
import Observation

/// Frequent UI changes are observed by their readers. Broadcasting these through AppModel's
/// ObservableObject publisher also rebuilt unrelated tables, charts and inspectors on each change.
/// Keep the existing model/bindings as the entry point, as with SessionState and ScanActivity.
@MainActor @Observable
final class WorkspaceViewState {
    var verdict = OverviewVerdict()
    var overviewStartup: OverviewStartup?
    var verdictBuildSeconds: TimeInterval = 0
    var liveSessionCount = 0
    var waitingForYou: [String] = []
    var capabilityContext: CapabilityContext = .all
    var capabilityBrowser = CapabilityBrowserState()
    var sessionQuery = SessionQuery()
    var sessionSelection: SessionRecord.ID?
    var sessionNavigationRevision: UInt64 = 0
    var resumingSessionIDs: Set<String> = []
    var gitChecksInFlight: Set<String> = []
    var isBenching = false
    var settingsTab: SettingsTab = .general
    var generalPane: GeneralPane = .workspace
    var sectionRequest: SidebarSection?
    var inventoryTabRequest: InventoryTab?
    var agentsTabRequest: AgentsTab?
    var overviewAnchorRequest: String?
    var showQuickNavigation = false
    var agentRequest: AgentKind?
    var projectRequest: String?
    var projectPage = ProjectDetail.Page.activity
    var skillRequest: SkillRecord.ID?
    var serverRequest: MCPServerRecord.ID?
    var subagentRequest: SubAgentRecord.ID?
    var instructionRequest: InstructionFileRecord.ID?
    var commandRequest: CommandRecord.ID?
    var isRefreshing = false
    var isPreparingScan = false
    var pendingRefresh: RefreshReason?
    var completedPhases: Set<ScanPhase> = []
    var actionNotice: String? {
        didSet {
            noticeSerial &+= 1
            noticeRecordID = nil
        }
    }
    private(set) var noticeSerial = 0
    var noticeRecordID: String?
}
