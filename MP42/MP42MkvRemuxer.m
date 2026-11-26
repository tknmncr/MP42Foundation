//
//  MP42MkvRemuxer.m
//  MP42Foundation
//

#import "MP42MkvRemuxer.h"

#import "MP42MkvTagWriter+Internal.h"
#import "MP42MatroskaTagMapping.h"
#import "MP42Metadata.h"
#import "MP42Track.h"
#import "MP42ChapterTrack.h"

#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <sys/stat.h>

// BlockGroups put their Block first; a small peek is enough to find the
// track number that decides keep/drop for the whole group.
static const uint64_t kBlockGroupPeekSize = 64 * 1024;

static NSError *RemuxError(MP42MkvError code, NSString *format, ...)
{
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [MP42Ebml errorWithCode:code message:@"%@", message];
}

// Subdata of a whole element (header + payload) within a scanned buffer.
static NSData *RemuxBufferSlice(NSData *buffer, MP42EbmlElement *el, uint64_t regionEnd)
{
    uint64_t end = [MP42Ebml payloadEndForElement:el regionEnd:regionEnd];
    return [buffer subdataWithRange:NSMakeRange((NSUInteger)el.start, (NSUInteger)(end - el.start))];
}

// Big-endian payload for an unsigned-integer element, minimal width unless
// a wider one is requested (SeekHead positions stay 8 bytes so the element
// size never changes when they are patched).
static NSData *MkvUIntData(uint64_t value, NSUInteger minWidth)
{
    NSUInteger width = 1;
    while (width < 8 && value >= ((uint64_t)1 << (8 * width))) {
        width++;
    }
    width = MAX(width, minWidth);

    NSMutableData *data = [NSMutableData dataWithLength:width];
    uint8_t *bytes = data.mutableBytes;
    for (NSUInteger i = 0; i < width; i++) {
        bytes[width - 1 - i] = (uint8_t)(value & 0xFF);
        value >>= 8;
    }
    return data;
}

// Signed integer payload in minimal two's-complement big-endian width
// (CueRelativePosition). Zero encodes as the single byte 0x00.
static NSData *MkvSIntData(int64_t value)
{
    NSUInteger width = 1;
    while (width < 8) {
        int64_t lo = -(INT64_C(1) << (8 * width - 1));
        int64_t hi = (INT64_C(1) << (8 * width - 1)) - 1;
        if (value >= lo && value <= hi) {
            break;
        }
        width++;
    }

    NSMutableData *data = [NSMutableData dataWithLength:width];
    uint8_t *bytes = data.mutableBytes;
    for (NSUInteger i = 0; i < width; i++) {
        bytes[width - 1 - i] = (uint8_t)((value >> (8 * (width - 1 - i))) & 0xFF);
    }
    return data;
}

static NSUInteger MkvIdWidth(uint32_t identifier)
{
    if (identifier >= 0x10000000u) return 4;
    if (identifier >= 0x200000u)   return 3;
    if (identifier >= 0x4000u)     return 2;
    return 1;
}

@interface MP42MkvRemuxer () {
    NSURL *_sourceURL;
    volatile BOOL _cancelled;
}
// Set while a remux runs so -cancel can abort the shared I/O helpers too.
@property (nonatomic, strong, nullable) MP42MkvTagWriter *activeHelper;
@end

@implementation MP42MkvRemuxer

- (instancetype)initWithSourceURL:(NSURL *)sourceURL
{
    self = [super init];
    if (self) {
        _sourceURL = [sourceURL copy];
    }
    return self;
}

- (NSURL *)sourceURL
{
    return _sourceURL;
}

- (void)cancel
{
    _cancelled = YES;
    [self.activeHelper cancel];
}

- (BOOL)checkCancelledWithError:(NSError **)outError
{
    if (_cancelled) {
        if (outError) {
            *outError = RemuxError(MP42MkvErrorCancelled, @"cancelled");
        }
        return NO;
    }
    return YES;
}

#pragma mark - Entry point

- (BOOL)remuxToURL:(NSURL *)destURL
          metadata:(MP42Metadata *)metadata
      sourceTracks:(NSArray<MP42Track *> *)sourceTracks
     currentTracks:(NSArray<MP42Track *> *)currentTracks
             error:(NSError **)outError
{
    _cancelled = NO;

    NSString *tempPath = nil;
    NSError *innerError = nil;
    BOOL ok = [self remuxToTempPath:&tempPath
                               dest:destURL
                           metadata:metadata
                       sourceTracks:sourceTracks
                      currentTracks:currentTracks
                              error:&innerError];
    if (ok) {
        // Temp lives in the destination directory, so the rename is atomic.
        if (rename([tempPath fileSystemRepresentation],
                   [destURL.path fileSystemRepresentation]) != 0) {
            ok = NO;
            innerError = RemuxError(MP42MkvErrorWriteFailed, @"Could not install %@ (%d)",
                                    destURL.lastPathComponent, errno);
        }
    }
    if (!ok && tempPath) {
        unlink([tempPath fileSystemRepresentation]);
    }
    if (!ok && outError) {
        *outError = innerError;
    }
    return ok;
}

- (BOOL)remuxToTempPath:(NSString **)outTempPath
                   dest:(NSURL *)destURL
               metadata:(MP42Metadata *)metadata
           sourceTracks:(NSArray<MP42Track *> *)sourceTracks
          currentTracks:(NSArray<MP42Track *> *)currentTracks
                  error:(NSError **)outError
{
    NSURL *destDir = destURL.URLByDeletingLastPathComponent;
    NSString *tempPath = [destDir.path stringByAppendingPathComponent:
                          [NSString stringWithFormat:@".subler-remux-%@.tmp", [[NSUUID UUID] UUIDString]]];
    int outFd = open([tempPath fileSystemRepresentation], O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (outFd < 0) {
        if (outError) {
            *outError = RemuxError(MP42MkvErrorWriteFailed, @"Could not create %@ (%d)",
                                   tempPath.lastPathComponent, errno);
        }
        return NO;
    }
    *outTempPath = tempPath;

    BOOL ok = [self remuxToFD:outFd
                         dest:destURL
                     metadata:metadata
                 sourceTracks:sourceTracks
                currentTracks:currentTracks
                        error:outError];

    // Match the source file's permission bits for the replaced file.
    if (ok) {
        struct stat st;
        if (stat(_sourceURL.fileSystemRepresentation, &st) == 0) {
            fchmod(outFd, st.st_mode & 07777);
        }
        if (fsync(outFd) != 0) {
            ok = NO;
            if (outError) {
                *outError = RemuxError(MP42MkvErrorWriteFailed, @"Sync error (%d)", errno);
            }
        }
    }
    close(outFd);
    return ok;
}

#pragma mark - Track pairing / payload building

// Filtered copy without the chapter pseudo-track (not a Matroska track).
static NSArray<MP42Track *> *RealTracksFromArray(NSArray<MP42Track *> *tracks)
{
    NSMutableArray<MP42Track *> *out = [NSMutableArray array];
    for (MP42Track *track in tracks) {
        if (![track isMemberOfClass:MP42ChapterTrack.class]) {
            [out addObject:track];
        }
    }
    return out;
}

// TrackNumber of a TrackEntry's payload; entries without one cannot be
// dropped (their blocks would be unidentifiable).
- (BOOL)trackNumberForEntry:(MP42EbmlElement *)entry
                     buffer:(NSData *)buffer
                  regionEnd:(uint64_t)regionEnd
                      value:(uint32_t *)outValue
                      error:(NSError **)outError
{
    NSArray<MP42EbmlElement *> *kids = [MP42Ebml scanBuffer:buffer
                                                       from:entry.dataStart
                                                     length:entry.dataSize
                                                      error:outError];
    if (!kids) {
        *outError = RemuxError(MP42MkvErrorUnsupported,
                               @"A track in %@ could not be parsed", _sourceURL.lastPathComponent);
        return NO;
    }
    for (MP42EbmlElement *kid in kids) {
        if (kid.identifier == MP42MkvElementTrackNumber && !kid.sizeIsUnknown && kid.dataSize > 0) {
            NSData *data = [buffer subdataWithRange:NSMakeRange((NSUInteger)kid.dataStart,
                                                                (NSUInteger)kid.dataSize)];
            uint64_t value = [MP42Ebml unsignedIntValueAt:data.bytes length:data.length];
            if (value > 0 && value <= 255) {
                *outValue = (uint32_t)value;
                return YES;
            }
        }
    }
    *outError = RemuxError(MP42MkvErrorUnsupported,
                           @"A removed track in %@ has no usable TrackNumber, so its data could not be located",
                           _sourceURL.lastPathComponent);
    return NO;
}

// Builds the new Tracks payload: kept entries run through the tag writer's
// field-diff edit (so name/language/enabled/forced edits ride along),
// dropped entries disappear. Collects the dropped TrackNumbers and an
// approximate dropped-payload size for the progress estimate.
- (BOOL)buildRemuxedTracksPayloadForFile:(MP42MkvFile *)file
                            sourceTracks:(NSArray<MP42Track *> *)realSource
                           currentTracks:(NSArray<MP42Track *> *)currentReal
                                   helper:(MP42MkvTagWriter *)helper
                                 payload:(NSData **)outPayload
                         droppedNumbers:(NSMutableSet<NSNumber *> *)droppedNumbers
                            droppedBytes:(uint64_t *)outDroppedBytes
                                   error:(NSError **)outError
{
    NSData *buf = file.tracks.payload;
    uint64_t regionEnd = buf.length;
    NSArray<MP42EbmlElement *> *kids = [MP42Ebml scanBuffer:buf from:0 length:regionEnd error:outError];
    if (!kids) {
        *outError = RemuxError(MP42MkvErrorUnsupported,
                               @"The tracks in %@ could not be parsed", _sourceURL.lastPathComponent);
        return NO;
    }

    NSUInteger entryCount = 0;
    for (MP42EbmlElement *kid in kids) {
        if (kid.identifier == MP42MkvElementTrackEntry) {
            entryCount++;
        }
    }
    if (entryCount != realSource.count) {
        *outError = RemuxError(MP42MkvErrorUnsupported,
                               @"%@ contains %lu tracks but the document started with %lu; revert the document before saving",
                               _sourceURL.lastPathComponent, (unsigned long)entryCount, (unsigned long)realSource.count);
        return NO;
    }
    for (MP42Track *track in currentReal) {
        if ([realSource indexOfObjectIdenticalTo:track] == NSNotFound) {
            *outError = RemuxError(MP42MkvErrorUnsupported,
                                   @"The document contains a track that is not stored in %@; only removal is supported",
                                   _sourceURL.lastPathComponent);
            return NO;
        }
    }

    NSMutableData *out = [NSMutableData data];
    NSUInteger modelIndex = 0;
    NSUInteger droppedCount = 0;
    uint64_t droppedBytes = 0;

    for (MP42EbmlElement *kid in kids) {
        BOOL isEntry = (kid.identifier == MP42MkvElementTrackEntry);
        if (!isEntry) {
            [out appendData:RemuxBufferSlice(buf, kid, regionEnd)];
            continue;
        }

        MP42Track *src = modelIndex < realSource.count ? realSource[modelIndex] : nil;
        modelIndex++;
        BOOL drop = src != nil && [currentReal indexOfObjectIdenticalTo:src] == NSNotFound;

        if (!drop) {
            if (kid.sizeIsUnknown || !src) {
                [out appendData:RemuxBufferSlice(buf, kid, regionEnd)];
                continue;
            }
            NSData *edited = [helper editTrackEntry:kid buffer:buf regionEnd:regionEnd track:src error:outError];
            if (!edited) {
                return NO;
            }
            [out appendData:edited];
        } else {
            if (kid.sizeIsUnknown) {
                *outError = RemuxError(MP42MkvErrorUnsupported,
                                       @"A removed track in %@ has an unknown-size element we cannot rewrite",
                                       _sourceURL.lastPathComponent);
                return NO;
            }
            uint32_t number = 0;
            if (![self trackNumberForEntry:kid buffer:buf regionEnd:regionEnd value:&number error:outError]) {
                return NO;
            }
            [droppedNumbers addObject:@(number)];
            droppedCount++;
            droppedBytes += src.dataLength;
        }
    }

    if (droppedCount == realSource.count) {
        *outError = RemuxError(MP42MkvErrorUnsupported, @"At least one track must remain in %@",
                               _sourceURL.lastPathComponent);
        return NO;
    }

    *outPayload = out;
    *outDroppedBytes = droppedBytes;
    return YES;
}

#pragma mark - Block helpers

// Track number carried by a SimpleBlock/Block payload, plus the block's
// signed 16-bit timecode relative to its cluster (outRelTC may be NULL).
- (BOOL)trackNumberAtBlockPayload:(uint64_t)payloadStart
                            limit:(uint64_t)limitEnd
                          scanner:(MP42EbmlScanner *)scanner
                            value:(uint32_t *)outValue
                         timecode:(int16_t *)outRelTC
                            error:(NSError **)outError
{
    NSUInteger avail = (NSUInteger)MIN((uint64_t)16, limitEnd - payloadStart);
    if (avail == 0) {
        *outError = RemuxError(MP42MkvErrorParse, @"A block in %@ is truncated",
                               _sourceURL.lastPathComponent);
        return NO;
    }
    NSData *head = [scanner readAtOffset:payloadStart length:avail error:outError];
    if (!head) {
        return NO;
    }
    uint32_t value = 0;
    NSUInteger consumed = [MP42Ebml blockTrackNumberAt:head.bytes available:head.length value:&value];
    if (consumed == 0 || value == 0 || value > 255) {
        *outError = RemuxError(MP42MkvErrorParse, @"A block in %@ has an invalid track number",
                               _sourceURL.lastPathComponent);
        return NO;
    }
    int16_t relTC = 0;
    if (outRelTC) {
        if (consumed + 2 > head.length) {
            *outError = RemuxError(MP42MkvErrorParse, @"A block in %@ is truncated",
                                   _sourceURL.lastPathComponent);
            return NO;
        }
        const uint8_t *tc = (const uint8_t *)head.bytes + consumed;
        relTC = (int16_t)((tc[0] << 8) | tc[1]);
    }
    *outValue = value;
    if (outRelTC) {
        *outRelTC = relTC;
    }
    return YES;
}

// Track number of a BlockGroup, taken from its Block child (BlockAdditions
// belong to that block's track, so deciding on the group is enough).
- (BOOL)trackNumberForBlockGroup:(MP42EbmlElement *)group
                         scanner:(MP42EbmlScanner *)scanner
                           value:(uint32_t *)outValue
                        timecode:(int16_t *)outRelTC
                           error:(NSError **)outError
{
    uint64_t peek = MIN(group.dataSize, kBlockGroupPeekSize);
    NSData *buf = [scanner readAtOffset:group.dataStart length:peek error:outError];
    if (!buf) {
        return NO;
    }
    NSArray<MP42EbmlElement *> *kids = [MP42Ebml scanBuffer:buf from:0 length:buf.length error:outError];
    if (!kids) {
        *outError = RemuxError(MP42MkvErrorParse, @"A block group in %@ could not be parsed",
                               _sourceURL.lastPathComponent);
        return NO;
    }
    for (MP42EbmlElement *kid in kids) {
        if (kid.identifier == MP42MkvElementBlock) {
            return [self trackNumberAtBlockPayload:group.dataStart + kid.dataStart
                                             limit:group.dataStart + group.dataSize
                                           scanner:scanner
                                             value:outValue
                                          timecode:outRelTC
                                             error:outError];
        }
    }
    *outError = RemuxError(MP42MkvErrorUnsupported, @"A block group in %@ has no Block element",
                           _sourceURL.lastPathComponent);
    return NO;
}

#pragma mark - Cluster rewriting

// Writes one filtered cluster (or skips it entirely when every block
// belonged to removed tracks). Appends a cue point for written clusters
// when the source had Cues.
- (BOOL)remuxClusterKid:(MP42MkvKid *)kid
                scanner:(MP42EbmlScanner *)scanner
                 helper:(MP42MkvTagWriter *)helper
                     fd:(int)fd
                 cursor:(uint64_t *)cursor
          segDataStart:(uint64_t)segDataStartAbs
              dataEnd:(uint64_t)dataEnd
      droppedNumbers:(NSSet<NSNumber *> *)droppedNumbers
            wantCues:(BOOL)wantCues
         cuesPayload:(NSMutableData *)cuesPayload
       totalEstimate:(uint64_t)totalEstimate
               error:(NSError **)outError
{
    if (![self checkCancelledWithError:outError]) {
        return NO;
    }

    uint64_t payloadStart = kid.el.dataStart;
    // An unknown-size cluster (only ever the last child) runs to the end of
    // the segment data — EOF for unknown-size segments, else the old segment
    // end (trailing padding is dropped with the rebuild).
    uint64_t payloadEnd = kid.el.sizeIsUnknown ? dataEnd : kid.el.end;

    NSArray<MP42EbmlElement *> *kids = [scanner scanChildrenFrom:payloadStart
                                                          length:payloadEnd - payloadStart
                                                           error:outError];
    if (!kids) {
        return NO;
    }

    NSMutableArray<MP42EbmlElement *> *kept = [NSMutableArray array];
    uint64_t keptTotal = 0;
    BOOL hadBlock = NO, keptBlock = NO;
    uint64_t timecode = 0;
    BOOL hasTimecode = NO;
    // First surviving block element per track (+ its block timecode): the
    // cue point references land on these once their output position is known.
    NSMutableDictionary<NSNumber *, MP42EbmlElement *> *firstBlockByTrack = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSNumber *> *blockRelTCByTrack = [NSMutableDictionary dictionary];

    for (MP42EbmlElement *child in kids) {
        if (child.sizeIsUnknown) {
            *outError = RemuxError(MP42MkvErrorUnsupported,
                                   @"A cluster in %@ contains an unknown-size element we cannot rewrite",
                                   _sourceURL.lastPathComponent);
            return NO;
        }

        switch (child.identifier) {
            case MP42MkvElementVoid:
                break; // padding: dropped

            case MP42MkvElementClusterTimeCode: {
                NSData *data = [scanner readAtOffset:child.dataStart length:child.dataSize error:outError];
                if (!data) {
                    return NO;
                }
                timecode = [MP42Ebml unsignedIntValueAt:data.bytes length:data.length];
                hasTimecode = YES;
                [kept addObject:child];
                keptTotal += child.totalSize;
                break;
            }

            case MP42MkvElementSimpleBlock: {
                hadBlock = YES;
                uint32_t number = 0;
                int16_t relTC = 0;
                if (![self trackNumberAtBlockPayload:child.dataStart
                                               limit:payloadEnd
                                             scanner:scanner
                                               value:&number
                                            timecode:&relTC
                                               error:outError]) {
                    return NO;
                }
                if ([droppedNumbers containsObject:@(number)]) {
                    break; // dropped
                }
                keptBlock = YES;
                if (!firstBlockByTrack[@(number)]) {
                    firstBlockByTrack[@(number)] = child;
                    blockRelTCByTrack[@(number)] = @(relTC);
                }
                [kept addObject:child];
                keptTotal += child.totalSize;
                break;
            }

            case MP42MkvElementBlockGroup: {
                hadBlock = YES;
                uint32_t number = 0;
                int16_t relTC = 0;
                if (![self trackNumberForBlockGroup:child scanner:scanner value:&number timecode:&relTC error:outError]) {
                    return NO;
                }
                if ([droppedNumbers containsObject:@(number)]) {
                    break; // dropped (BlockAdditions of this group go with it)
                }
                keptBlock = YES;
                if (!firstBlockByTrack[@(number)]) {
                    firstBlockByTrack[@(number)] = child;
                    blockRelTCByTrack[@(number)] = @(relTC);
                }
                [kept addObject:child];
                keptTotal += child.totalSize;
                break;
            }

            default:
                // Position, PrevSize, PrevDuration, unknown children: verbatim.
                [kept addObject:child];
                keptTotal += child.totalSize;
                break;
        }
    }

    if (!hadBlock) {
        // Nothing block-like: copy the raw region (keeps the unknown-size
        // trailing form intact for a final blockless cluster).
        return [helper copyFromScanner:scanner
                                source:kid.el.start
                                length:payloadEnd - kid.el.start
                                  toFD:fd
                             outOffset:cursor
                         totalEstimate:totalEstimate
                                 error:outError];
    }
    if (!keptBlock) {
        return YES; // cluster emptied by the removal: skip it whole
    }

    uint64_t clusterRel = *cursor - segDataStartAbs;

    NSMutableData *header = [NSMutableData data];
    [MP42Ebml appendId:MP42MkvElementCluster to:header];
    [MP42Ebml appendSize:keptTotal to:header]; // materializes an unknown-size header
    if (![helper appendData:header toFD:fd outOffset:cursor error:outError]) {
        return NO;
    }

    NSMutableDictionary<NSNumber *, NSNumber *> *firstOutRelByTrack = [NSMutableDictionary dictionary];
    for (MP42EbmlElement *child in kept) {
        uint64_t outPos = *cursor;
        for (NSNumber *num in firstBlockByTrack) {
            if (firstBlockByTrack[num] == child) {
                firstOutRelByTrack[num] = @(outPos - segDataStartAbs);
            }
        }
        if (![helper copyFromScanner:scanner
                              source:child.start
                              length:child.totalSize
                                toFD:fd
                           outOffset:cursor
                       totalEstimate:totalEstimate
                               error:outError]) {
            return NO;
        }
    }

    // One CuePoint per written cluster, with a CueTrackPositions for every
    // surviving track present in it — same shape libebml/mkvmerge emit, so
    // readers see the same index entries they saw before the removal.
    if (wantCues && hasTimecode) {
        NSMutableData *point = [NSMutableData data];
        [MP42Ebml appendElement:MP42MkvElementCueTime payload:MkvUIntData(timecode, 1) to:point];
        NSArray<NSNumber *> *numbers = [firstOutRelByTrack.allKeys sortedArrayUsingSelector:@selector(compare:)];
        for (NSNumber *num in numbers) {
            NSMutableData *trackPositions = [NSMutableData data];
            [MP42Ebml appendElement:MP42MkvElementCueTrack payload:MkvUIntData(num.unsignedLongLongValue, 1) to:trackPositions];
            [MP42Ebml appendElement:MP42MkvElementCueClusterPosition payload:MkvUIntData(clusterRel, 1) to:trackPositions];
            int64_t relative = (int64_t)firstOutRelByTrack[num].longLongValue - (int64_t)clusterRel;
            if (relative != 0) {
                [MP42Ebml appendElement:MP42MkvElementCueRelativePosition payload:MkvSIntData(relative) to:trackPositions];
            }
            [MP42Ebml appendElement:MP42MkvElementCueTrackPositions payload:trackPositions to:point];
        }
        [MP42Ebml appendElement:MP42MkvElementCuePoint payload:point to:cuesPayload];
    }
    return YES;
}

#pragma mark - SeekHead

// A Seek entry whose SeekPosition payload is a fixed-width placeholder;
// records where that payload sits relative to the SeekHead payload start
// so it can be pwrite-patched once final positions are known.
static void MkvAppendSeekEntry(NSMutableData *seekHeadPayload,
                               uint32_t targetID,
                               NSUInteger *outPatchRel)
{
    NSMutableData *idBytes = [NSMutableData data];
    [MP42Ebml appendId:targetID to:idBytes];

    NSMutableData *seekPayload = [NSMutableData data];
    [MP42Ebml appendElement:MP42MkvElementSeekID payload:idBytes to:seekPayload];
    NSUInteger positionPayloadOffset = seekPayload.length + MkvIdWidth(MP42MkvElementSeekPosition) +
                                       [MP42Ebml encodedLengthForSizeValue:8];
    [MP42Ebml appendElement:MP42MkvElementSeekPosition payload:MkvUIntData(0, 8) to:seekPayload];

    NSUInteger seekElementOffset = seekHeadPayload.length;
    [MP42Ebml appendElement:MP42MkvElementSeek payload:seekPayload to:seekHeadPayload];

    if (outPatchRel) {
        NSUInteger seekHeaderSize = MkvIdWidth(MP42MkvElementSeek) +
                                    [MP42Ebml encodedLengthForSizeValue:seekPayload.length];
        *outPatchRel = seekElementOffset + seekHeaderSize + positionPayloadOffset;
    }
}

#pragma mark - Main remux

- (BOOL)remuxToFD:(int)outFd
             dest:(NSURL *)destURL
         metadata:(MP42Metadata *)metadata
     sourceTracks:(NSArray<MP42Track *> *)sourceTracks
    currentTracks:(NSArray<MP42Track *> *)currentTracks
            error:(NSError **)outError
{
    MP42MkvTagWriter *helper = [[MP42MkvTagWriter alloc] initWithURL:_sourceURL];
    helper.expectedFileSize = self.expectedFileSize;
    helper.expectedModificationDate = self.expectedModificationDate;
    helper.progressHandler = self.progressHandler;
    self.activeHelper = helper;

    MP42EbmlScanner *scanner = [MP42EbmlScanner scannerWithURL:_sourceURL error:outError];
    if (!scanner) {
        self.activeHelper = nil;
        return NO;
    }

    BOOL ok = NO;
    do {
        if (![helper checkStalenessWithError:outError]) {
            break;
        }
        MP42MkvFile *file = [helper scanFile:scanner error:outError];
        if (!file || !file.tracks) {
            if (file && outError) {
                *outError = RemuxError(MP42MkvErrorUnsupported, @"%@ has no Tracks element",
                                       _sourceURL.lastPathComponent);
            }
            break;
        }

        NSArray<MP42Track *> *realSource = RealTracksFromArray(sourceTracks);
        NSArray<MP42Track *> *currentReal = RealTracksFromArray(currentTracks);

        NSMutableSet<NSNumber *> *droppedNumbers = [NSMutableSet set];
        uint64_t droppedBytes = 0;
        NSData *newTracks = nil;
        if (![self buildRemuxedTracksPayloadForFile:file
                                       sourceTracks:realSource
                                      currentTracks:currentReal
                                             helper:helper
                                           payload:&newTracks
                                   droppedNumbers:droppedNumbers
                                      droppedBytes:&droppedBytes
                                             error:outError]) {
            break;
        }

        NSData *newTags = [helper buildTagsPayloadForMetadata:metadata file:file error:outError];
        if (!newTags) {
            break;
        }
        BOOL tagsShouldExist = newTags.length > 0;

        NSData *newAtt = nil;
        BOOL attChanged = NO, attShouldExist = NO;
        if (![helper buildAttachmentsPayloadForMetadata:metadata
                                                  file:file
                                               payload:&newAtt
                                               changed:&attChanged
                                          shouldExist:&attShouldExist
                                                 error:outError]) {
            break;
        }
        BOOL writeAttPayload = attShouldExist && attChanged && newAtt != nil;

        BOOL wantCues = file.cues.count > 0;

        // Locate the verbatim-carry top-level elements.
        MP42MkvKid *infoKid = nil, *chaptersKid = nil;
        NSMutableArray<MP42MkvKid *> *extras = [NSMutableArray array];
        for (MP42MkvKid *kid in file.kids) {
            if (kid.kind != MP42MkvKidKeep) {
                continue;
            }
            uint32_t identifier = kid.el.identifier;
            if (identifier == MP42MkvElementSegmentInfo && !infoKid) {
                infoKid = kid;
            } else if (identifier == MP42MkvElementChapters && !chaptersKid) {
                chaptersKid = kid;
            } else if (identifier != MP42MkvElementVoid) {
                [extras addObject:kid];
            }
        }

        // Progress: the output is roughly the input minus the dropped payload.
        uint64_t totalEstimate = scanner.fileSize > droppedBytes ? scanner.fileSize - droppedBytes
                                                                 : scanner.fileSize;

        // ---- SeekHead plan (fixed size, placeholder positions) ----
        NSMutableArray<NSNumber *> *seekIds = [NSMutableArray array];
        NSMutableArray<NSNumber *> *seekPatchRels = [NSMutableArray array];
        NSMutableData *seekHeadPayload = [NSMutableData data];
        NSUInteger patchRel = 0;
        MkvAppendSeekEntry(seekHeadPayload, MP42MkvElementTracks, &patchRel);
        [seekIds addObject:@(MP42MkvElementTracks)];
        [seekPatchRels addObject:@(patchRel)];
        if (chaptersKid) {
            MkvAppendSeekEntry(seekHeadPayload, MP42MkvElementChapters, &patchRel);
            [seekIds addObject:@(MP42MkvElementChapters)];
            [seekPatchRels addObject:@(patchRel)];
        }
        if (attShouldExist) {
            MkvAppendSeekEntry(seekHeadPayload, MP42MkvElementAttachments, &patchRel);
            [seekIds addObject:@(MP42MkvElementAttachments)];
            [seekPatchRels addObject:@(patchRel)];
        }
        if (tagsShouldExist) {
            MkvAppendSeekEntry(seekHeadPayload, MP42MkvElementTags, &patchRel);
            [seekIds addObject:@(MP42MkvElementTags)];
            [seekPatchRels addObject:@(patchRel)];
        }
        if (wantCues) {
            MkvAppendSeekEntry(seekHeadPayload, MP42MkvElementCues, &patchRel);
            [seekIds addObject:@(MP42MkvElementCues)];
            [seekPatchRels addObject:@(patchRel)];
        }
        NSData *seekHeadElement = nil;
        {
            NSMutableData *data = [NSMutableData data];
            [MP42Ebml appendElement:MP42MkvElementSeekHead payload:seekHeadPayload to:data];
            seekHeadElement = data;
        }
        NSUInteger seekHeadPayloadRelInElement = MkvIdWidth(MP42MkvElementSeekHead) +
                                                 [MP42Ebml encodedLengthForSizeValue:seekHeadPayload.length];

        // ---- Write ----
        uint64_t cursor = 0;

        // EBML header (and any bytes before the Segment) verbatim.
        if (![helper copyFromScanner:scanner
                              source:0
                              length:file.segment.start
                                toFD:outFd
                           outOffset:&cursor
                       totalEstimate:totalEstimate
                               error:outError]) {
            break;
        }

        // Segment: unknown size (the stream-copy equivalent of mkvmerge).
        NSMutableData *segHeader = [NSMutableData data];
        [MP42Ebml appendId:MP42MkvElementSegment to:segHeader];
        [MP42Ebml appendUnknownSizeOfWidth:8 to:segHeader];
        if (![helper appendData:segHeader toFD:outFd outOffset:&cursor error:outError]) {
            break;
        }
        uint64_t segDataStartAbs = cursor;

        if (![helper appendData:seekHeadElement toFD:outFd outOffset:&cursor error:outError]) {
            break;
        }
        uint64_t seekHeadPayloadAbs = cursor - seekHeadElement.length + seekHeadPayloadRelInElement;

        if (infoKid &&
            ![helper copyFromScanner:scanner
                              source:infoKid.el.start
                              length:infoKid.el.totalSize
                                toFD:outFd
                           outOffset:&cursor
                       totalEstimate:totalEstimate
                               error:outError]) {
            break;
        }
        BOOL extrasFailed = NO;
        for (MP42MkvKid *kid in extras) {
            if (![helper copyFromScanner:scanner
                                  source:kid.el.start
                                  length:kid.el.totalSize
                                    toFD:outFd
                               outOffset:&cursor
                           totalEstimate:totalEstimate
                                   error:outError]) {
                extrasFailed = YES;
                break;
            }
        }
        if (extrasFailed) {
            break;
        }

        NSMutableDictionary<NSNumber *, NSNumber *> *finalRels = [NSMutableDictionary dictionary];

        // Tracks (new payload).
        NSMutableData *tracksElement = [NSMutableData data];
        [MP42Ebml appendElement:MP42MkvElementTracks payload:newTracks to:tracksElement];
        finalRels[@(MP42MkvElementTracks)] = @(cursor - segDataStartAbs);
        if (![helper appendData:tracksElement toFD:outFd outOffset:&cursor error:outError]) {
            break;
        }

        // Chapters verbatim.
        if (chaptersKid) {
            finalRels[@(MP42MkvElementChapters)] = @(cursor - segDataStartAbs);
            if (![helper copyFromScanner:scanner
                                  source:chaptersKid.el.start
                                  length:chaptersKid.el.totalSize
                                    toFD:outFd
                               outOffset:&cursor
                           totalEstimate:totalEstimate
                                   error:outError]) {
                break;
            }
        }

        // Clusters, filtered.
        uint64_t segmentDataEnd = file.segmentSizeUnknown ? scanner.fileSize
                                                          : file.segDataStart + file.segDataLen;
        NSMutableData *cuesPayload = [NSMutableData data];
        BOOL clustersFailed = NO;
        for (MP42MkvKid *kid in file.kids) {
            if (kid.kind != MP42MkvKidCluster) {
                continue;
            }
            if (![self remuxClusterKid:kid
                               scanner:scanner
                                helper:helper
                                    fd:outFd
                                cursor:&cursor
                          segDataStart:segDataStartAbs
                              dataEnd:segmentDataEnd
                       droppedNumbers:droppedNumbers
                            wantCues:wantCues
                         cuesPayload:cuesPayload
                       totalEstimate:totalEstimate
                               error:outError]) {
                clustersFailed = YES;
                break;
            }
        }
        if (clustersFailed) {
            break;
        }

        // Attachments.
        if (attShouldExist) {
            finalRels[@(MP42MkvElementAttachments)] = @(cursor - segDataStartAbs);
            if (writeAttPayload) {
                NSMutableData *attElement = [NSMutableData data];
                [MP42Ebml appendElement:MP42MkvElementAttachments payload:newAtt to:attElement];
                if (![helper appendData:attElement toFD:outFd outOffset:&cursor error:outError]) {
                    break;
                }
            } else if (![helper copyFromScanner:scanner
                                         source:file.attachments.el.start
                                         length:file.attachments.el.totalSize
                                           toFD:outFd
                                      outOffset:&cursor
                                  totalEstimate:totalEstimate
                                          error:outError]) {
                break;
            }
        }

        // Tags.
        if (tagsShouldExist) {
            finalRels[@(MP42MkvElementTags)] = @(cursor - segDataStartAbs);
            NSMutableData *tagsElement = [NSMutableData data];
            [MP42Ebml appendElement:MP42MkvElementTags payload:newTags to:tagsElement];
            if (![helper appendData:tagsElement toFD:outFd outOffset:&cursor error:outError]) {
                break;
            }
        }

        // Cues at the very end (only when the source had them).
        if (wantCues) {
            finalRels[@(MP42MkvElementCues)] = @(cursor - segDataStartAbs);
            NSMutableData *cuesElement = [NSMutableData data];
            [MP42Ebml appendElement:MP42MkvElementCues payload:cuesPayload to:cuesElement];
            if (![helper appendData:cuesElement toFD:outFd outOffset:&cursor error:outError]) {
                break;
            }
        }

        // Patch the SeekHead placeholders with their final positions.
        BOOL patchFailed = NO;
        for (NSUInteger i = 0; i < seekIds.count; i++) {
            NSNumber *rel = finalRels[seekIds[i]];
            if (!rel) {
                continue;
            }
            uint64_t patchOffset = seekHeadPayloadAbs + seekPatchRels[i].unsignedLongLongValue;
            if (![helper writeData:MkvUIntData(rel.unsignedLongLongValue, 8)
                                fd:outFd
                            offset:patchOffset
                             error:outError]) {
                patchFailed = YES;
                break;
            }
        }
        if (patchFailed) {
            if (outError && !*outError) {
                *outError = RemuxError(MP42MkvErrorWriteFailed, @"Could not patch the SeekHead of %@",
                                       destURL.lastPathComponent);
            }
            break;
        }

        if (self.progressHandler) {
            self.progressHandler(1.0);
        }
        ok = YES;
    } while (0);

    [scanner close];
    self.activeHelper = nil;
    return ok;
}

@end
