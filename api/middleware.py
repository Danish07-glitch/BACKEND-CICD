from django.http import HttpResponse

HEALTH_PATHS = {"/healthz", "/healthz/"}


class HealthCheckMiddleware:
    """Answer /healthz with 200 before Django checks the Host header.

    The ALB health check and the kubelet probes call the pod by its IP address,
    so the Host header is something like "10.0.12.34:8000". That isn't in
    ALLOWED_HOSTS, and Django would answer 400. This middleware is listed first
    in settings.MIDDLEWARE and returns before anything reads the host, so only
    this one fixed path skips the check. Every other request is validated as
    usual.
    """

    def __init__(self, get_response):
        self.get_response = get_response

    def __call__(self, request):
        if request.path in HEALTH_PATHS:
            return HttpResponse("ok", content_type="text/plain")
        return self.get_response(request)
