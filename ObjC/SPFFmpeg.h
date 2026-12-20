#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// In-process FFmpeg (libavformat/libavcodec/libswresample linked into the app).
/// iOS can't launch the `ffmpeg` program, so this wraps the libraries directly and offers
/// exactly the jobs the app needs: merge streams, convert audio, add cover art and tags.
/// If the FFmpeg libraries weren't part of the build, `isAvailable` is NO and every call fails cleanly.
@interface SPFFmpeg : NSObject

@property (class, readonly) BOOL isAvailable;
@property (class, readonly) NSString *versionString;

/// Is this encoder (e.g. "libmp3lame", "aac", "flac") compiled in?
+ (BOOL)hasEncoder:(NSString *)name;

/// Copies (or converts) streams from `inputs` into `output`; the container follows the output extension.
///
/// - inputs: one file with everything, or several files (e.g. video-only + audio-only).
///   The first video and first audio stream found are used.
/// - audioEncoder: nil = copy every stream untouched. Otherwise decode the audio and encode it
///   ("aac", "libmp3lame", "flac", "pcm_s16le"); inputs must then contain just audio.
/// - bitrate: kbit/s for lossy encoders, 0 = default.
/// - cover: JPEG/PNG to attach as cover art (mp4, m4a, mp3 outputs only; ignored otherwise).
/// - metadata: tags such as title, artist, album, date, comment.
/// - progress: called often with 0...1. Return NO to cancel.
+ (BOOL)processInputs:(NSArray<NSString *> *)inputs
               output:(NSString *)output
         audioEncoder:(nullable NSString *)audioEncoder
              bitrate:(NSInteger)bitrate
                cover:(nullable NSString *)cover
             metadata:(nullable NSDictionary<NSString *, NSString *> *)metadata
             progress:(nullable BOOL (^)(double fraction))progress
                error:(NSError * _Nullable * _Nullable)error;

/// The general form of the above, for jobs with more options. Keys of `job`:
///   inputs [String] (required), output String (required),
///   audioEncoder String, bitrate Int, sampleRate Int, channels Int,
///   cover String, metadata [String: String], copyMetadata Bool (keep the first file's tags and cover),
///   dropVideo Bool, dropAudio Bool,
///   start Double, end Double (seconds; trims by copying, so a video cut begins on the keyframe at or before `start`).
///   videoEncoder String ("h264_videotoolbox", "hevc_videotoolbox", "mpeg4"… nil = copy the video), videoBitrate Int (kbit/s),
///   videoFilter String and audioFilter String (libavfilter chains such as "scale=-2:720" or "volume=1.5"),
///   fps Int, videoOptions String and audioOptions String (encoder options as "key=value:key=value").
///   videoPixFmt String (pixel format override, e.g. "yuv444p10le").
///   Re-encoded video is cut exactly at `start`; copied video begins on the keyframe before it.
+ (BOOL)runJob:(NSDictionary<NSString *, id> *)job
      progress:(nullable BOOL (^)(double fraction))progress
         error:(NSError * _Nullable * _Nullable)error;

/// What is in a file: format, duration, bitrate, tags and one entry per stream.
+ (nullable NSDictionary<NSString *, id> *)probeFile:(NSString *)path
                                               error:(NSError * _Nullable * _Nullable)error;

@end

/// Error code used when `progress` returned NO.
extern const NSInteger SPFFmpegCancelledCode;

NS_ASSUME_NONNULL_END
