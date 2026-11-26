//
//  MP42MkvRemuxer.h
//  MP42Foundation
//
//  Rebuilds a whole Matroska file, stream-copying every block verbatim
//  (no decode/re-encode) except the blocks of tracks the model dropped —
//  the job mkvpropedit cannot do (it corresponds to mkvmerge's copy mode
//  with tracks deselected). Used when the user deletes tracks in a
//  tags-only document, when the user adds a subtitle file to one, and for
//  MKV Save-As to another URL.
//
//  The Tracks, Tags and Attachments payloads are built with the exact
//  model-diff builders MP42MkvTagWriter uses, so a remux save applies
//  metadata edits, cover art and the four per-track fields in the same
//  pass. SeekHead entries and (when the source had Cues) the Cues element
//  are regenerated with fresh positions; no source block header is ever
//  modified, so the remaining tracks' TrackNumber values may be gapped
//  after a removal (valid Matroska, and what avoids any block rewrite).
//
//  Added tracks: a model track absent from sourceTracks (by identity) must
//  be an MP42SubtitleTrack whose URL ends in .srt/.ssa/.ass; its text is
//  re-parsed from the URL at save time (the model never holds it) and
//  written as S_TEXT/UTF8 BlockGroup{Block, BlockDuration} elements, past
//  a fresh appended TrackEntry numbered past every number in the file.
//  Blocks land in the original cluster whose Timecode window contains them
//  (merged by timestamp); pathologically long clusters, emptied clusters
//  and blocks outside every cluster's int16 range get their own
//  synthesized Cluster elements instead — no original cluster is split.
//  Chapters: by default the source Chapters element is copied verbatim.
//  Setting replacementChapters regenerates it from the model track —
//  EditionEntry{ChapterAtom{ChapterTimeStart/End, ChapterDisplay{
//  ChapterString}}} — with times converted from the model's milliseconds
//  to absolute nanoseconds (chapter timecodes are ns in the wild, not
//  TimecodeScale ticks), sorted ascending (ties clamped to previous + 1
//  ms, as mkvmerge requires), each atom's end being the next atom's start
//  and the last atom ending at the track duration when known.
//  A replacement track with zero chapters removes the element (and its
//  SeekHead entry) entirely. Chapters live before the Clusters, so any
//  size change shifts every following byte — full-rebuild territory, which
//  is why chapter writing lives here and not in MP42MkvTagWriter.
//
//  Guarantees / edges:
//   - Blocks, CodecPrivate data and Info are copied byte-for-byte, except
//     that an existing Info Duration is recomputed to the end of the last
//     written block (plus 1 ms) whenever the pass measured one, so a
//     removal no longer leaves an overstated duration behind. Files whose
//     Info never had a Duration keep having none.
//   - Dangling references to removed tracks (DefaultTrackUID,
//     ChapterTrackUID) are preserved; readers ignore unknown UIDs.
//   - In-place writes go through a temp file in the destination directory
//     and an atomic rename; the staleness guard checks the *source* size
//     and mtime as usual.
//   - Refuses: multiple Segments, unknown-size elements other than the
//     trailing cluster, unknown-size elements inside Tracks or clusters,
//     remuxes that would leave zero tracks, and added tracks that are not
//     parseable .srt/.ssa/.ass subtitle files.
//   - SSA styling is stripped to plain text (same conversion the MP4 mux
//     path applies); per-line SRT "!!!" forced markers and top-position
//     markers are not carried into the Matroska blocks.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class MP42Metadata;
@class MP42Track;
@class MP42ChapterTrack;

@interface MP42MkvRemuxer : NSObject

@property (nonatomic, readonly) NSURL *sourceURL;

// When set, the remux refuses to touch a source file whose size or
// modification date no longer matches (callers snapshot these when the
// document is read). Leave unset for Save-As onto a fresh destination.
@property (nonatomic) uint64_t expectedFileSize;
@property (nonatomic, copy, nullable) NSDate *expectedModificationDate;

// Called on the remuxing thread with a 0...1 estimate; may be nil.
@property (nonatomic, copy, nullable) void (^progressHandler)(double progress);

// nil (default): the source Chapters element is copied verbatim. Non-nil:
// the Chapters element is rebuilt from this track's chapters (see the
// header notes); a track with no chapters removes the element. Timestamps
// are model milliseconds (timescale 1000); they are written as absolute
// nanoseconds (x1e6) — Matroska chapter timecodes are ns regardless of
// the segment's TimecodeScale, as mkvtoolnix and ffmpeg both read them.
@property (nonatomic, strong, nullable) MP42ChapterTrack *replacementChapters;

- (instancetype)initWithSourceURL:(NSURL *)sourceURL;

// sourceTracks must be the tracks exactly as the importer produced them
// (file order, chapter pseudo-track filtered out) — TrackEntry elements
// are paired with them by position. currentTracks is the document model's
// track list after user edits; entries whose paired sourceTracks object
// is no longer present (compared by object identity) are removed, and
// model tracks with no sourceTracks counterpart are appended as new
// S_TEXT/UTF8 subtitle tracks (see the header notes).
//
// Safe to call from another thread while -cancel may fire; the write
// aborts at the next chunk boundary and the partial temp file is
// discarded.
- (BOOL)remuxToURL:(NSURL *)destURL
          metadata:(MP42Metadata *)metadata
      sourceTracks:(NSArray<MP42Track *> *)sourceTracks
     currentTracks:(NSArray<MP42Track *> *)currentTracks
             error:(NSError * _Nullable *)outError;

- (void)cancel;

@end

NS_ASSUME_NONNULL_END
