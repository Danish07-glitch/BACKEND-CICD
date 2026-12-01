from django.http import JsonResponse
from django.views.decorators.http import require_GET


@require_GET
def hello_world(request):
    """Return the greeting the React app renders."""
    name = request.GET.get("name", "World")
    return JsonResponse({"message": f"Hello, {name}!"})
