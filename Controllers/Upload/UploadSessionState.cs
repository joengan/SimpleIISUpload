using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using Newtonsoft.Json;

namespace SimpleIISUpload.Controllers
{
    internal sealed class UploadSessionState
    {
        public string UploadId { get; set; }
        public string UploadToken { get; set; }
        public string UploadKind { get; set; }
        public string OriginalFileName { get; set; }
        public string RelativePath { get; set; }
        public string StoredRelativePath { get; set; }
        public string StoredFileName { get; set; }
        public string Mode { get; set; }
        public long FileSize { get; set; }
        public int ChunkSize { get; set; }
        public DateTime LastUpdatedUtc { get; set; }
        public Dictionary<int, string> ChunkHashes { get; set; }

        [JsonIgnore]
        public long ChunkCount => FileSize == 0 ? 0 : (FileSize - 1) / ChunkSize + 1;

        // An out-of-order write can extend the file past gaps, so length alone is not progress.
        [JsonIgnore]
        public long UploadedBytes => ChunkHashes.Keys.Sum(index => (long)GetChunkLength(index));

        public int GetChunkLength(int index)
        {
            return (int)Math.Min(ChunkSize, FileSize - (long)index * ChunkSize);
        }

        public void CheckStoredChunks(string path)
        {
            if (!File.Exists(path))
            {
                ChunkHashes.Clear();
                return;
            }

            using (var stream = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
            {
                if (stream.Length > FileSize)
                {
                    stream.SetLength(FileSize);
                }

                var buffer = new byte[81920];
                foreach (int index in ChunkHashes.Keys.OrderBy(i => i).ToArray())
                {
                    if (index < 0 || index >= ChunkCount)
                    {
                        ChunkHashes.Remove(index);
                        continue;
                    }

                    stream.Position = (long)index * ChunkSize;
                    int length = GetChunkLength(index);
                    if (stream.Position + length > stream.Length
                        || ComputeChunkHash(stream, length, buffer) != ChunkHashes[index])
                    {
                        ChunkHashes.Remove(index);
                    }
                }
            }
        }

        public bool StoreVerifiedChunk(string path, int index, string hash, Stream input)
        {
            // Never extend a missing or truncated file past an already acknowledged range.
            bool hasChunks = ChunkHashes.Count > 0;
            if (hasChunks && !File.Exists(path))
            {
                return false;
            }

            using (var output = new FileStream(path, hasChunks ? FileMode.Open : FileMode.Create, FileAccess.Write, FileShare.None))
            {
                if (hasChunks && output.Length < Math.Min(FileSize, ((long)ChunkHashes.Keys.Max() + 1) * ChunkSize))
                {
                    return false;
                }

                string previousHash;
                if (ChunkHashes.TryGetValue(index, out previousHash) && previousHash == hash)
                {
                    return true;
                }

                input.Position = 0;
                output.Position = (long)index * ChunkSize;
                input.CopyTo(output);
            }

            ChunkHashes[index] = hash;
            return true;
        }

        public static string ComputeChunkHash(Stream input, int length, byte[] buffer)
        {
            using (var sha256 = new SHA256Cng())
            {
                while (length > 0)
                {
                    int read = input.Read(buffer, 0, Math.Min(length, buffer.Length));
                    if (read == 0)
                    {
                        return null;
                    }

                    sha256.TransformBlock(buffer, 0, read, null, 0);
                    length -= read;
                }

                sha256.TransformFinalBlock(Array.Empty<byte>(), 0, 0);
                return BitConverter.ToString(sha256.Hash).Replace("-", "").ToLowerInvariant();
            }
        }
    }
}
