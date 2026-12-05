using System;
using System.Net.Http;

public static class QwenHttpHelper
{
    public static HttpClient NewInsecure(int timeoutSec)
    {
        HttpClientHandler h = new HttpClientHandler();
        h.ServerCertificateCustomValidationCallback = (m, c, ch, e) => true;
        HttpClient cli = new HttpClient(h);
        cli.Timeout = TimeSpan.FromSeconds(timeoutSec);
        return cli;
    }

    public static HttpClient NewStrict(int timeoutSec)
    {
        HttpClient cli = new HttpClient();
        cli.Timeout = TimeSpan.FromSeconds(timeoutSec);
        return cli;
    }
}
