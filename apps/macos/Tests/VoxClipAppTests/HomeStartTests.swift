import Foundation
import Testing
@testable import VoxClip

@MainActor struct HomeStartTests {
    @Test func firstLaunchPresentsTheApprovedCopyAndActions() {
        #expect(HomeStartView.headline == "Drop a video. Get a postable clip.")
        #expect(HomeStartView.promise == "Claude chooses the format. You keep control of the cut.")
        #expect(HomeStartView.formats == "Drop a video or folder · MOV, MP4, M4V")
        #expect(HomeStartView.claudeTitle == "Claude does it all")
        #expect(HomeStartView.claudeDetail == "In Claude mode, Claude picks the structure and makes the first cut. Review it before you post.")
        #expect(HomeView.noRecentProjects == "No recent projects yet")
        #expect(HomeView.recentProjectsDetail == "Projects you make or open will appear here.")
        #expect(HomeFileAction.allCases.map(\.title) == ["Import Video…", "Open Project…"])
    }

    @Test func returningHomeCapsRecentsAfterSearchingAndSorting() {
        let projects = ["Zulu", "Delta", "Echo", "Bravo", "Aardvark"].map { name in
            (url: URL(fileURLWithPath: "/\(name).voxclip"), title: name)
        }
        #expect(HomeView.matchingProjects(projects, query: "", sortByName: false, limited: true) == projects.prefix(4).map(\.url))
        #expect(HomeView.matchingProjects(projects, query: "VARK", sortByName: false, limited: true) == [projects[4].url])
        #expect(HomeView.matchingProjects(projects, query: "", sortByName: true, limited: true) == [4, 3, 1, 2].map { projects[$0].url })
        #expect(HomeView.matchingProjects(projects, query: "", sortByName: false, limited: false) == projects.map(\.url))
    }

    @Test func dragOverShowsTheInsetPrompt() {
        #expect(HomeStartView.dropPrompt(targeted: false) == nil)
        let prompt = HomeStartView.dropPrompt(targeted: true)
        #expect(prompt?.title == "Drop your source video")
        #expect(prompt?.detail == "Import the take · MOV, MP4, M4V.")
    }

    @Test func fileActionsUseTheExistingPickerModes() {
        var choices: [[Bool]] = []
        for action in HomeFileAction.allCases {
            action.perform { projectsOnly, moviesOnly in choices.append([projectsOnly, moviesOnly]) }
        }
        #expect(choices == [[false, true], [true, false]])
    }

    @Test func projectsSidebarDropFindsTheFirstSupportedVideo() {
        let project = URL(fileURLWithPath: "/synthetic.voxclip")
        let video = URL(fileURLWithPath: "/synthetic.MOV")
        var opened: [URL] = []
        #expect(!ExplorerView.acceptProjectVideoDrop([project]) { opened.append($0) })
        #expect(ExplorerView.acceptProjectVideoDrop([project, video]) { opened.append($0) })
        #expect(opened == [video])
    }

    @Test func dropForwardsTheFirstURLToTheExistingFileRouter() {
        let movie = URL(fileURLWithPath: "/take.mov")
        let folder = URL(fileURLWithPath: "/card", isDirectory: true)
        var opened: [URL] = []
        #expect(!WorkspaceView.acceptDrop([]) { opened.append($0) })
        #expect(WorkspaceView.acceptDrop([movie, folder]) { opened.append($0) })
        #expect(WorkspaceView.acceptDrop([folder]) { opened.append($0) })
        #expect(opened == [movie, folder])
    }
}
