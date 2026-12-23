namespace CiRepo.Api;

/// <summary>Health page: status, the commit SHA of the running build and the environment's public URL.</summary>
public record HealthResponse(string Status, string Sha, string? Url);
