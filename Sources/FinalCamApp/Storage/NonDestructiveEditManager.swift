import Foundation
import FinalCamCore

/// Manages undo/redo, reset-to-original, and persistent edit recipe updates across app restarts.
@MainActor
public final class NonDestructiveEditManager: ObservableObject {
    @Published public var record: FinalCamAssetRecord
    @Published public var draftRecipe: EditRecipe

    private let assetManager: PhotoAssetManager

    public init(record: FinalCamAssetRecord, assetManager: PhotoAssetManager? = nil) {
        self.record = record
        self.draftRecipe = record.currentRecipe
        self.assetManager = assetManager ?? .shared
    }

    public var canUndo: Bool { record.editHistory.canUndo }
    public var canRedo: Bool { record.editHistory.canRedo }

    public func commit(label: String, renderedPreviewData: Data?) throws {
        var next = record
        next.editHistory.commit(label: label, recipe: draftRecipe)
        try assetManager.updateRecord(next, renderedPreviewData: renderedPreviewData)
        record = next
        draftRecipe = next.currentRecipe
    }

    public func undo(renderedPreviewData: Data? = nil) throws {
        var next = record
        let undone = next.editHistory.undo()
        try assetManager.updateRecord(next, renderedPreviewData: renderedPreviewData)
        record = next
        draftRecipe = undone
    }

    public func redo(renderedPreviewData: Data? = nil) throws {
        var next = record
        let redone = next.editHistory.redo()
        try assetManager.updateRecord(next, renderedPreviewData: renderedPreviewData)
        record = next
        draftRecipe = redone
    }

    public func resetToOriginal(renderedPreviewData: Data? = nil) throws {
        var next = record
        let orig = next.editHistory.resetToOriginal()
        try assetManager.updateRecord(next, renderedPreviewData: renderedPreviewData)
        record = next
        draftRecipe = orig
    }
}
