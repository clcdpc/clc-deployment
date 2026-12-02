if ($null -eq ('ClcReleaseTests.RecordingHandler' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace ClcReleaseTests {
    public sealed class MeasuredFileStream : System.IO.FileStream {
        private byte[] firstBuffer;
        public bool ReusedBuffer { get; private set; } = true;
        public int LargestRead { get; private set; }
        public int Reads { get; private set; }
        public MeasuredFileStream(string path) : base(path, System.IO.FileMode.Open, System.IO.FileAccess.Read) {}
        public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken token) {
            firstBuffer ??= buffer;
            ReusedBuffer &= ReferenceEquals(buffer, firstBuffer);
            LargestRead = Math.Max(LargestRead, count);
            Reads++;
            return base.ReadAsync(buffer, offset, count, token);
        }
    }

    public sealed class FailingReadStream : System.IO.MemoryStream {
        private readonly bool waitForTimeout;
        public bool ReadCanceled { get; private set; }
        public FailingReadStream(byte[] bytes, bool wait) : base(bytes) { waitForTimeout = wait; }
        public override async Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken token) {
            if (Position == 0) return await base.ReadAsync(buffer, offset, Math.Min(count, 32), token);
            if (waitForTimeout) {
                if (!token.CanBeCanceled) throw new InvalidOperationException("Read deadline missing.");
                try { await Task.Delay(TimeSpan.FromSeconds(3), token); }
                catch (OperationCanceledException) { ReadCanceled = true; throw; }
            }
            throw new System.IO.IOException("fixture interruption");
        }
    }

    public sealed class ResponseSpec {
        public int StatusCode;
        public string Location;
        public string Link;
        public HttpContent Content;
    }

    public sealed class RecordingHandler : HttpMessageHandler {
        public readonly List<string> RequestUris = new List<string>();
        public readonly List<string> AuthorizationValues = new List<string>();
        public readonly List<string> AcceptValues = new List<string>();
        public readonly List<string> RequestMethods = new List<string>();
        public readonly Queue<ResponseSpec> Responses = new Queue<ResponseSpec>();
        public bool HeadersCanceled { get; private set; }

        public void Enqueue(int statusCode, string location, byte[] body, string link = null) {
            Responses.Enqueue(new ResponseSpec { StatusCode = statusCode, Location = location, Link = link,
                Content = new ByteArrayContent(body ?? Array.Empty<byte>()) });
        }

        public void EnqueueContent(int statusCode, string location, HttpContent content) {
            Responses.Enqueue(new ResponseSpec { StatusCode = statusCode, Location = location, Content = content });
        }

        public void EnqueuePendingHeaders() { Responses.Enqueue(null); }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            RequestUris.Add(request.RequestUri.AbsoluteUri);
            AuthorizationValues.Add(request.Headers.Authorization == null ? null : request.Headers.Authorization.ToString());
            AcceptValues.Add(request.Headers.Accept.ToString());
            RequestMethods.Add(request.Method.Method);
            if (Responses.Count == 0) throw new InvalidOperationException("No response was queued for the HTTP request.");
            ResponseSpec item = Responses.Dequeue();
            if (item == null) {
                try { await Task.Delay(TimeSpan.FromSeconds(3), cancellationToken); }
                catch (OperationCanceledException) { HeadersCanceled = true; throw; }
                throw new InvalidOperationException("Header deadline missing.");
            }
            HttpResponseMessage response = new HttpResponseMessage((HttpStatusCode)item.StatusCode);
            response.Content = item.Content;
            if (!String.IsNullOrEmpty(item.Location)) response.Headers.Location = new Uri(item.Location, UriKind.RelativeOrAbsolute);
            if (item.Link != null) response.Headers.Add("Link", item.Link);
            return response;
        }
    }
}
'@ -ErrorAction Stop
}
