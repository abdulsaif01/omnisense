from typing import Dict, List, Optional, Any
from pydantic import BaseModel, Field


class QueryRequest(BaseModel):
    query: str = Field(..., description="Recognized voice or typed natural-language user query")
    image_b64: Optional[str] = Field(None, description="Optional base64-encoded camera frame image")
    user_id: Optional[str] = Field("default_user", description="Identifier for persistent visual memory")
    intent_hint: Optional[str] = Field(None, description="Optional on-device classified intent hint")
    confidence: Optional[str] = Field(None, description="Optional on-device confidence tier")
    scene_name: Optional[str] = Field("default", description="Scene identifier for temporal change detection")
    session_id: Optional[str] = Field(None, description="Optional active task session identifier")
    query_embedding: Optional[List[float]] = Field(None, description="Optional visual embedding for similarity retrieval")
    confirm_save: bool = Field(False, description="Whether expiry extraction save has been confirmed by user")


class QueryResponse(BaseModel):
    success: bool
    intent: str
    response: str
    data: Dict[str, Any] = Field(default_factory=dict)
    error: Optional[str] = None


class MemoryStoreRequest(BaseModel):
    object_name: str
    user_defined_name: str
    location_context: str
    description: Optional[str] = ""
    embedding: List[float] = Field(default_factory=list)
    user_id: Optional[str] = "default_user"
    confidence: float = 0.90


class MemoryRetrieveRequest(BaseModel):
    query: str
    user_id: Optional[str] = "default_user"
    query_embedding: Optional[List[float]] = None


class ExpiryCheckRequest(BaseModel):
    item: Optional[str] = None
    category: Optional[str] = "general"
    expiry_date: Optional[str] = None
    query: Optional[str] = None
    user_id: Optional[str] = "default_user"


class ExpiryStoreRequest(BaseModel):
    item: str
    category: Optional[str] = "general"
    expiry_date: str
    source: Optional[str] = "manual"
    user_id: Optional[str] = "default_user"


class ChangeBaselineRequest(BaseModel):
    image_b64: Optional[str] = None
    scene_name: Optional[str] = "default"
    user_id: Optional[str] = "default_user"
    objects: Optional[List[Dict[str, Any]]] = None


class TaskAdvanceRequest(BaseModel):
    query: str
    image_b64: Optional[str] = None
    user_id: Optional[str] = "default_user"
    action: Optional[str] = None


class PrivacyClearRequest(BaseModel):
    user_id: Optional[str] = "default_user"
    scope: Optional[str] = "all"
