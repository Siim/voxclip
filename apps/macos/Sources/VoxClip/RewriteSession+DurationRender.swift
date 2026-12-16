import Foundation
import VoxClipCore
import VoxClipMedia

extension RewriteSession {
    func durationRenderPreparer() -> VideoDurationRenderPreparer {
        VoiceTakeService.durationRenderPreparer(for: editor,
                                                isCurrent: { [weak self] in self?.current == true },
                                                expectedScope: { [weak self] in self?.scope ?? .full },
                                                requireUnchangedLiveProject: true)
    }
}
