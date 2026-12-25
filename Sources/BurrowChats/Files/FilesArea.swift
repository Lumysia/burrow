import BurrowCore
import Foundation

package final class FilesArea: Files {
    let service: FileService

    package init(service: FileService) {
        self.service = service
    }

    package func add(_ source: FileSource, readers: FileReaders) async throws(BurrowError) -> FileRef { try await service.add(source, readers: readers) }
    package func fetch(_ file: FileRef, to destination: FileLocation, route: FetchRoute) -> any FileFetch { service.fetch(file, to: destination, route: route) }
    package func moved(_ file: FileRef, to location: FileLocation) async -> Bool { await service.moved(file, to: location) }
    package func stopOffering(_ file: FileRef) async { await service.stopOffering(file) }
    package func setStorageLimit(_ bytes: UInt64?) async throws(BurrowError) { try await service.setStorageLimit(bytes) }
    package func keepAttachments(_ keeping: AttachmentKeeping?) async { await service.keepAttachments(keeping) }
}
