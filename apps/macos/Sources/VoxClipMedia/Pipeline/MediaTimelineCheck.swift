import Foundation
import VoxClipCore

public enum MediaTimelineCheck {
    public static func run(project: Project, clipID: String, names: [String], shared: SharedResources?, projectURL: URL?) async -> JSONValue {
        var bounds: [String: MediaInterval] = [:]
        if let clip = project.edits.clips.first(where: { $0.id == clipID }),
           clip.playParts.dropFirst().contains(where: { $0.transition != nil && $0.transition != .cut }) {
            let clock = ProjectClock.build(project)
            let references = [project.media.source] + project.media.additionalSources
            for region in clock.regions {
                guard let reference = references.first(where: { $0.contentKey == region.key }),
                      let url = try? HarnessTools.sourceURL(reference, projectURL: projectURL),
                      let recording = try? await CompositionRecording(url: url, includesAudio: false) else { continue }
                bounds[region.key] = StoryPictureLayer.pictureBounds(recording.videoRange, scale: Int32(clock.sampleRate), offset: Int64(region.offsetSamples))
            }
        }
        return HarnessTools.timelineCheck(project: project, clipID: clipID, names: names, shared: shared,
                                          projectURL: projectURL, pictureBounds: bounds)
    }
}
